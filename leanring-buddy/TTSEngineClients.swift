//
//  TTSEngineClients.swift
//  leanring-buddy
//
//  The pluggable TTS engines behind the panel's Voice setting, plus the
//  VoiceTTSSpeaker facade the pipeline talks to. Every engine answers the
//  same three questions: speak this text, are you playing, stop.
//
//  - LocalTTSClient: any OpenAI-compatible /audio/speech server (Kokoro,
//    openai-edge-tts, ...) on this Mac or LAN.
//  - AutomaticTTSClient: macOS built-in AVSpeechSynthesizer, voice matched
//    to the Language setting.
//  - VoiceTTSSpeaker: rebuilds the engine whenever the TTS config changes
//    (engine, voice ID, key, address, speed, language) and routes calls.
//

import AVFoundation
import Foundation

// MARK: - Engine protocol

@MainActor
protocol TTSEngineClient: AnyObject {
    /// Sends `text` to the engine and starts playback. Returns once audio
    /// has begun (matching the ElevenLabs client's contract).
    func speakText(_ text: String) async throws
    /// Whether audio is currently playing back.
    var isPlaying: Bool { get }
    /// Stops any in-progress playback immediately.
    func stopPlayback()
}

// MARK: - Local (OpenAI-compatible) engine

/// Speaks through an OpenAI-compatible POST /audio/speech endpoint, e.g.
/// Kokoro (model "kokoro", voice "af_heart") or openai-edge-tts.
@MainActor
final class LocalTTSClient: TTSEngineClient {
    private let baseURL: String
    private let model: String
    private let voice: String
    private let apiKey: String
    private let speed: Double
    private let session: URLSession

    private var audioPlayer: AVAudioPlayer?

    init(address: String, model: String, voice: String, apiKey: String, speed: Double) {
        self.baseURL = TTSSettings.normalizedLocalBase(address)
        self.model = model
        self.voice = voice
        self.apiKey = apiKey
        self.speed = speed

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: configuration)
    }

    func speakText(_ text: String) async throws {
        var request = URLRequest(url: URL(string: "\(baseURL)/audio/speech")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let body: [String: Any] = [
            "model": model,
            "voice": voice,
            "input": text,
            "response_format": "mp3",
            "speed": speed,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "LocalTTS", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid response from \(baseURL)"])
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "LocalTTS", code: httpResponse.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "TTS API error (\(httpResponse.statusCode)): \(errorBody)"])
        }

        try Task.checkCancellation()

        let player = try AVAudioPlayer(data: data)
        self.audioPlayer = player
        player.play()
        print("🔊 Local TTS (\(model)/\(voice)): playing \(data.count / 1024)KB audio")
    }

    var isPlaying: Bool {
        audioPlayer?.isPlaying ?? false
    }

    func stopPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
    }
}

// MARK: - Automatic (macOS built-in) engine

/// Speaks with macOS's built-in AVSpeechSynthesizer, picking a system voice
/// for the configured language. Returns as soon as speaking starts; poll
/// `isPlaying` (or call `stopPlayback`) from there, like the HTTP engines.
@MainActor
final class AutomaticTTSClient: TTSEngineClient {
    private let synthesizer = AVSpeechSynthesizer()
    private let languageCode: String
    private let speed: Double

    init(languageCode: String, speed: Double) {
        self.languageCode = languageCode
        self.speed = speed
    }

    func speakText(_ text: String) async throws {
        // A fresh utterance replaces whatever is queued; callers that need a
        // hard stop use stopPlayback().
        stopPlayback()

        let utterance = AVSpeechUtterance(string: text)
        if let voice = AVSpeechSynthesisVoice(language: languageCode) {
            utterance.voice = voice
        } else {
            // No system voice for this language — fall back to whatever
            // default voice is installed rather than staying silent.
            print("⚠️ Automatic TTS: no system voice for \(languageCode), using default")
        }
        utterance.rate = Float(Double(AVSpeechUtteranceDefaultSpeechRate) * speed)
        utterance.volume = 1.0
        synthesizer.speak(utterance)
    }

    var isPlaying: Bool {
        synthesizer.isSpeaking || synthesizer.isPaused
    }

    func stopPlayback() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}

// MARK: - Facade

/// The single TTS entry point the pipeline uses. Rebuilds the underlying
/// engine whenever the configuration (engine kind, voice, key, address,
/// speed, language) changes — same pattern as CompanionManager.claudeAPI.
@MainActor
final class VoiceTTSSpeaker {
    private var client: (any TTSEngineClient)?
    private var configKey = ""

    /// Identity of the current TTS configuration. Long-lived speakers
    /// compare this to know when to rebuild. Key hashes only — never the
    /// raw key.
    private var currentConfigKey: String {
        var hasher = Hasher()
        hasher.combine(TTSSettings.elevenLabsAPIKey())
        hasher.combine(TTSSettings.localAPIKey())
        let settings = TTSSettings.shared
        let base = settings.activeEngine.rawValue
        return "\(base)|\(settings.elevenLabsVoiceID)|\(settings.elevenLabsModel)|\(settings.localAddress)|\(settings.localModel)|\(settings.localVoice)|\(settings.speed.rawValue)|\(settings.language.rawValue)|\(hasher.finalize())"
    }

    /// A human-readable description of the engine currently in effect, for
    /// the debug window ("ElevenLabs (direct)", "ElevenLabs (Clicky proxy)",
    /// "Own server kokoro/af_heart", "Automatic vi-VN").
    var engineDescription: String {
        let settings = TTSSettings.shared
        switch settings.activeEngine {
        case .elevenLabs:
            let hasKey = !TTSSettings.elevenLabsAPIKey().isEmpty
            let hasVoice = !settings.elevenLabsVoiceID.isEmpty
            if hasKey && hasVoice {
                return "ElevenLabs (direct, \(settings.elevenLabsModel))"
            }
            return "ElevenLabs (Clicky proxy)"
        case .localServer:
            return "Own server \(settings.localModel)/\(settings.localVoice)"
        case .automatic:
            return "Automatic \(settings.language.rawValue)"
        }
    }

    private func currentClient() -> any TTSEngineClient {
        let key = currentConfigKey
        if let client, configKey == key { return client }

        let settings = TTSSettings.shared
        let newClient: any TTSEngineClient
        switch settings.activeEngine {
        case .elevenLabs:
            let apiKey = TTSSettings.elevenLabsAPIKey()
            if !apiKey.isEmpty && !settings.elevenLabsVoiceID.isEmpty {
                newClient = ElevenLabsTTSClient(
                    direct: apiKey,
                    voiceID: settings.elevenLabsVoiceID,
                    model: settings.elevenLabsModel,
                    speed: settings.speed.multiplier
                )
            } else {
                // No key/voice yet — keep the bundled worker proxy path.
                newClient = ElevenLabsTTSClient(proxyURL: "\(CompanionManager.workerBaseURL)/tts")
            }
        case .localServer:
            newClient = LocalTTSClient(
                address: settings.localAddress,
                model: settings.localModel,
                voice: settings.localVoice,
                apiKey: TTSSettings.localAPIKey(),
                speed: settings.speed.multiplier
            )
        case .automatic:
            newClient = AutomaticTTSClient(
                languageCode: settings.language.rawValue,
                speed: settings.speed.multiplier
            )
        }

        client = newClient
        configKey = key
        return newClient
    }

    /// Speaks `text` through the configured engine. Logs the engine to the
    /// debug window so "what did the AI do" includes how it answered.
    /// No-op while the panel's Talk back switch is off.
    func speak(_ text: String) async throws {
        guard TTSSettings.shared.isEnabled else { return }
        let engine = currentClient()
        AIDebugLog.shared.log(.stage, "TTS engine: \(engineDescription)")
        try await engine.speakText(text)
    }

    var isPlaying: Bool {
        client?.isPlaying ?? false
    }

    func stop() {
        client?.stopPlayback()
    }
}
