//
//  WhisperStreamingTranscriptionProvider.swift
//  leanring-buddy
//
//  Local Whisper (mlx) transcription provider. Audio is buffered as PCM16
//  while recording; on requestFinalTranscript the full clip is wrapped in
//  a WAV and POSTed to the local STT server (default
//  http://127.0.0.1:8788). Whisper is batch, not streaming, so there are
//  no incremental transcript updates — only the final transcript.
//

import AVFoundation
import Foundation

struct WhisperTranscriptionProviderError: LocalizedError {
    let message: String

    var errorDescription: String? {
        message
    }
}

final class WhisperStreamingTranscriptionProvider: BuddyTranscriptionProvider {
    private let serverURL = URL(string:
        AppBundleConfiguration.stringValue(forKey: "WhisperSTTServerURL")
            ?? "http://127.0.0.1:8788"
    )!

    let displayName = "Local Whisper"
    let requiresSpeechRecognitionPermission = false

    var isConfigured: Bool {
        // No keys required; the only requirement is the local server,
        // which is probed lazily at session start.
        true
    }

    var unavailableExplanation: String? {
        nil
    }

    func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) async throws -> any BuddyStreamingTranscriptionSession {
        // Fail fast with an actionable message if the STT server is down.
        var healthRequest = URLRequest(url: serverURL.appendingPathComponent("health"))
        healthRequest.timeoutInterval = 3
        do {
            let (_, response) = try await URLSession.shared.data(for: healthRequest)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw WhisperTranscriptionProviderError(
                    message: "Local Whisper server is not responding at \(serverURL) — start it with: clicky-services start"
                )
            }
        } catch {
            throw WhisperTranscriptionProviderError(
                message: "Local Whisper server unreachable at \(serverURL): \(error.localizedDescription)"
            )
        }

        return WhisperStreamingTranscriptionSession(
            serverURL: serverURL,
            onTranscriptUpdate: onTranscriptUpdate,
            onFinalTranscriptReady: onFinalTranscriptReady,
            onError: onError
        )
    }
}

private final class WhisperStreamingTranscriptionSession: BuddyStreamingTranscriptionSession {
    // Batch whisper on M1: short clips finish in ~2s, long holds can take
    // ~20s+ — give the dictation manager generous slack.
    let finalTranscriptFallbackDelaySeconds: TimeInterval = 30.0

    private struct TranscriptionResponse: Decodable {
        let text: String
    }

    private static let targetSampleRate = 16_000

    private let serverURL: URL
    private let onTranscriptUpdate: (String) -> Void
    private let onFinalTranscriptReady: (String) -> Void
    private let onError: (Error) -> Void

    private let stateQueue = DispatchQueue(label: "com.learningbuddy.whisper.transcription")
    private let audioPCM16Converter = BuddyPCM16AudioConverter(
        targetSampleRate: 16_000
    )
    private let urlSession: URLSession

    private var bufferedPCM16AudioData = Data()
    private var hasRequestedFinalTranscript = false
    private var hasDeliveredFinalTranscript = false
    private var isCancelled = false

    init(
        serverURL: URL,
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        self.serverURL = serverURL
        self.onTranscriptUpdate = onTranscriptUpdate
        self.onFinalTranscriptReady = onFinalTranscriptReady
        self.onError = onError

        let urlSessionConfiguration = URLSessionConfiguration.default
        urlSessionConfiguration.timeoutIntervalForRequest = 90
        urlSessionConfiguration.timeoutIntervalForResource = 120
        urlSessionConfiguration.waitsForConnectivity = true
        self.urlSession = URLSession(configuration: urlSessionConfiguration)
    }

    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) {
        guard let audioPCM16Data = audioPCM16Converter.convertToPCM16Data(from: audioBuffer),
              !audioPCM16Data.isEmpty else {
            return
        }

        stateQueue.async {
            guard !self.hasRequestedFinalTranscript, !self.isCancelled else { return }
            self.bufferedPCM16AudioData.append(audioPCM16Data)
        }
    }

    func requestFinalTranscript() {
        stateQueue.async {
            guard !self.hasRequestedFinalTranscript, !self.isCancelled else { return }
            self.hasRequestedFinalTranscript = true

            let bufferedPCM16AudioData = self.bufferedPCM16AudioData
            // Fire-and-forget: the task already re-checks isCancelled at every
            // step, and cancelling the in-flight HTTP upload is done through
            // urlSession.invalidateAndCancel(). Deliberately NOT stored in a
            // var — a stored Task read from cancel()/deinit on other threads
            // is a data race that corrupted the heap (the voice-mode crash).
            Task { [weak self] in
                await self?.transcribeBufferedAudio(bufferedPCM16AudioData)
            }
        }
    }

    func cancel() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.isCancelled = true
            self.bufferedPCM16AudioData.removeAll(keepingCapacity: false)
        }

        urlSession.invalidateAndCancel()
    }

    private func transcribeBufferedAudio(_ bufferedPCM16AudioData: Data) async {
        guard !Task.isCancelled else { return }

        let trimmedAudioDataIsEmpty = stateQueue.sync {
            isCancelled || bufferedPCM16AudioData.isEmpty
        }

        if trimmedAudioDataIsEmpty {
            deliverFinalTranscript("")
            return
        }

        let wavAudioData = BuddyWAVFileBuilder.buildWAVData(
            fromPCM16MonoAudio: bufferedPCM16AudioData,
            sampleRate: Self.targetSampleRate
        )

        do {
            let transcriptText = try await requestTranscription(for: wavAudioData)
            guard !stateQueue.sync(execute: { isCancelled }) else { return }

            if !transcriptText.isEmpty {
                onTranscriptUpdate(transcriptText)
            }

            deliverFinalTranscript(transcriptText)
        } catch {
            guard !stateQueue.sync(execute: { isCancelled }) else { return }
            print("[Whisper Transcription] ❌ Upload failed (audio size: \(wavAudioData.count) bytes): \(error.localizedDescription)")
            onError(error)
        }
    }

    private func requestTranscription(for wavAudioData: Data) async throws -> String {
        let transcriptionURL = serverURL.appendingPathComponent("stt")
        var request = URLRequest(url: transcriptionURL)
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = wavAudioData

        let (responseData, response) = try await urlSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WhisperTranscriptionProviderError(
                message: "Local Whisper server returned an invalid response."
            )
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let responseText = String(data: responseData, encoding: .utf8) ?? "Unknown error"
            throw WhisperTranscriptionProviderError(
                message: "Whisper transcription failed: \(responseText)"
            )
        }

        if let transcriptionResponse = try? JSONDecoder().decode(
            TranscriptionResponse.self,
            from: responseData
        ) {
            return transcriptionResponse.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let responseText = String(data: responseData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !responseText.isEmpty {
            return responseText
        }

        throw WhisperTranscriptionProviderError(
            message: "Local Whisper server returned an empty transcript."
        )
    }

    /// Check-and-set runs on stateQueue; the consumer callback fires outside
    /// the queue. This var is mutated ONLY here (under stateQueue).
    private func deliverFinalTranscript(_ transcriptText: String) {
        let shouldDeliver = stateQueue.sync { () -> Bool in
            guard !hasDeliveredFinalTranscript else { return false }
            hasDeliveredFinalTranscript = true
            return true
        }
        guard shouldDeliver else { return }
        onFinalTranscriptReady(transcriptText)
    }

    deinit {
        // THREAD-SAFETY RULES (voice-mode crash lives here — keep them):
        // 1. deinit runs on whichever thread dropped the last strong ref —
        //    usually stateQueue, when one of our own blocks finishes.
        // 2. NEVER enqueue a block capturing self from deinit: retaining an
        //    object whose deinit is already running is a Swift runtime fatal
        //    error (SIGABRT in swift_deallocClassInstance).
        // 3. Never read/write other stored properties here without
        //    synchronization; the only call made is URLSession's
        //    invalidateAndCancel(), which is documented thread-safe.
        urlSession.invalidateAndCancel()
    }
}
