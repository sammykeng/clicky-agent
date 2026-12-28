//
//  BuddyDictationManager.swift
//  leanring-buddy
//
//  Shared push-to-talk dictation manager for the help chat and brainstorm buddy.
//  Captures microphone audio with AVAudioEngine, routes it into the active
//  transcription provider, and hands the final draft back to the active input bar.
//

import AppKit
import AVFoundation
import Combine
import Foundation
import Speech

enum BuddyPushToTalkShortcut {
    enum ShortcutOption: String, CaseIterable {
        case shiftFunction
        case controlOption
        case shiftControl
        case controlOptionSpace
        case shiftControlSpace

        var displayText: String {
            switch self {
            case .shiftFunction:
                return "shift + fn"
            case .controlOption:
                return "ctrl + option"
            case .shiftControl:
                return "shift + control"
            case .controlOptionSpace:
                return "ctrl + option + space"
            case .shiftControlSpace:
                return "shift + control + space"
            }
        }

        var keyCapsuleLabels: [String] {
            switch self {
            case .shiftFunction:
                return ["shift", "fn"]
            case .controlOption:
                return ["ctrl", "option"]
            case .shiftControl:
                return ["shift", "control"]
            case .controlOptionSpace:
                return ["ctrl", "option", "space"]
            case .shiftControlSpace:
                return ["shift", "control", "space"]
            }
        }

        fileprivate var modifierOnlyFlags: NSEvent.ModifierFlags? {
            switch self {
            case .shiftFunction:
                return [.shift, .function]
            case .controlOption:
                return [.control, .option]
            case .shiftControl:
                return [.shift, .control]
            case .controlOptionSpace, .shiftControlSpace:
                return nil
            }
        }

        fileprivate var spaceShortcutModifierFlags: NSEvent.ModifierFlags? {
            switch self {
            case .shiftFunction:
                return nil
            case .controlOption:
                return nil
            case .shiftControl:
                return nil
            case .controlOptionSpace:
                return [.control, .option]
            case .shiftControlSpace:
                return [.shift, .control]
            }
        }
    }

    enum ShortcutTransition {
        case none
        case pressed
        case released
    }

    private enum ShortcutEventType {
        case flagsChanged
        case keyDown
        case keyUp
    }

    /// The user-selected push-to-talk shortcut. Persisted to UserDefaults so
    /// the choice survives app restarts, and picked up live by the event tap
    /// (which re-reads it on every event).
    private static let shortcutDefaultsKey = "buddyPushToTalkShortcutOption"

    static var currentShortcutOption: ShortcutOption = {
        let raw = UserDefaults.standard.string(forKey: shortcutDefaultsKey)
        return ShortcutOption(rawValue: raw ?? "") ?? .controlOption
    }()

    /// Called by the panel's shortcut dropdown. Persists the choice and makes
    /// it effective immediately — no monitor restart needed, because
    /// shortcutTransition reads currentShortcutOption on every event.
    static func setCurrentShortcutOption(_ option: ShortcutOption) {
        currentShortcutOption = option
        UserDefaults.standard.set(option.rawValue, forKey: shortcutDefaultsKey)
    }

    static let pushToTalkKeyCode: UInt16 = 49 // Space
    static var pushToTalkDisplayText: String { currentShortcutOption.displayText }
    static var pushToTalkTooltipText: String { "push to talk (\(pushToTalkDisplayText))" }

    static func shortcutTransition(
        for event: NSEvent,
        wasShortcutPreviouslyPressed: Bool
    ) -> ShortcutTransition {
        guard let shortcutEventType = shortcutEventType(for: event.type) else { return .none }

        return shortcutTransition(
            for: shortcutEventType,
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags.intersection(.deviceIndependentFlagsMask),
            wasShortcutPreviouslyPressed: wasShortcutPreviouslyPressed
        )
    }

    static func shortcutTransition(
        for eventType: CGEventType,
        keyCode: UInt16,
        modifierFlagsRawValue: UInt64,
        wasShortcutPreviouslyPressed: Bool
    ) -> ShortcutTransition {
        guard let shortcutEventType = shortcutEventType(for: eventType) else { return .none }

        return shortcutTransition(
            for: shortcutEventType,
            keyCode: keyCode,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(modifierFlagsRawValue))
                .intersection(.deviceIndependentFlagsMask),
            wasShortcutPreviouslyPressed: wasShortcutPreviouslyPressed
        )
    }

    private static func shortcutEventType(for eventType: NSEvent.EventType) -> ShortcutEventType? {
        switch eventType {
        case .flagsChanged:
            return .flagsChanged
        case .keyDown:
            return .keyDown
        case .keyUp:
            return .keyUp
        default:
            return nil
        }
    }

    private static func shortcutEventType(for eventType: CGEventType) -> ShortcutEventType? {
        switch eventType {
        case .flagsChanged:
            return .flagsChanged
        case .keyDown:
            return .keyDown
        case .keyUp:
            return .keyUp
        default:
            return nil
        }
    }

    private static func shortcutTransition(
        for shortcutEventType: ShortcutEventType,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        wasShortcutPreviouslyPressed: Bool
    ) -> ShortcutTransition {
        if let modifierOnlyFlags = currentShortcutOption.modifierOnlyFlags {
            guard shortcutEventType == .flagsChanged else { return .none }

            let isShortcutCurrentlyPressed = modifierFlags.contains(modifierOnlyFlags)

            if isShortcutCurrentlyPressed && !wasShortcutPreviouslyPressed {
                return .pressed
            }

            if !isShortcutCurrentlyPressed && wasShortcutPreviouslyPressed {
                return .released
            }

            return .none
        }

        guard let pushToTalkModifierFlags = currentShortcutOption.spaceShortcutModifierFlags else {
            return .none
        }

        let matchesModifierFlags = modifierFlags.isSuperset(of: pushToTalkModifierFlags)

        if shortcutEventType == .keyDown
            && keyCode == pushToTalkKeyCode
            && matchesModifierFlags
            && !wasShortcutPreviouslyPressed {
            return .pressed
        }

        if shortcutEventType == .keyUp
            && keyCode == pushToTalkKeyCode
            && wasShortcutPreviouslyPressed {
            return .released
        }

        return .none
    }
}

enum BuddyDictationPermissionProblem {
    case microphoneAccessDenied
    case speechRecognitionDenied
}

private enum BuddyDictationStartSource {
    case microphoneButton
    case keyboardShortcut
}

private struct BuddyDictationDraftCallbacks {
    let updateDraftText: (String) -> Void
    let submitDraftText: (String) -> Void
}

@MainActor
final class BuddyDictationManager: NSObject, ObservableObject {
    private static let defaultFinalTranscriptFallbackDelaySeconds: TimeInterval = 2.4
    private static let recordedAudioPowerHistoryLength = 44
    private static let recordedAudioPowerHistoryBaselineLevel: CGFloat = 0.02
    private static let recordedAudioPowerHistorySampleIntervalSeconds: TimeInterval = 0.07

    @Published private(set) var isRecordingFromMicrophoneButton = false
    @Published private(set) var isRecordingFromKeyboardShortcut = false
    @Published private(set) var isKeyboardShortcutSessionActiveOrFinalizing = false
    @Published private(set) var isFinalizingTranscript = false
    @Published private(set) var isPreparingToRecord = false
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var recordedAudioPowerHistory = Array(
        repeating: BuddyDictationManager.recordedAudioPowerHistoryBaselineLevel,
        count: BuddyDictationManager.recordedAudioPowerHistoryLength
    )
    @Published private(set) var microphoneButtonRecordingStartedAt: Date?
    @Published private(set) var transcriptionProviderDisplayName = ""
    @Published var lastErrorMessage: String?
    @Published private(set) var currentPermissionProblem: BuddyDictationPermissionProblem?

    var isDictationInProgress: Bool {
        isPreparingToRecord || isRecordingFromMicrophoneButton || isRecordingFromKeyboardShortcut || isFinalizingTranscript
    }

    var isActivelyRecordingAudio: Bool {
        isRecordingFromMicrophoneButton || isRecordingFromKeyboardShortcut
    }

    var isMicrophoneButtonActivelyRecordingAudio: Bool {
        isRecordingFromMicrophoneButton
    }

    var isMicrophoneButtonSessionBusy: Bool {
        activeStartSource == .microphoneButton
            && (isPreparingToRecord || isRecordingFromMicrophoneButton || isFinalizingTranscript)
    }

    var needsInitialPermissionPrompt: Bool {
        if transcriptionProvider.requiresSpeechRecognitionPermission {
            return AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
                || SFSpeechRecognizer.authorizationStatus() == .notDetermined
        }

        return AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
    }

    private let transcriptionProvider: any BuddyTranscriptionProvider
    private let audioEngine = AVAudioEngine()
    private var activeTranscriptionSession: (any BuddyStreamingTranscriptionSession)?
    private var activeStartSource: BuddyDictationStartSource?
    private var draftCallbacks: BuddyDictationDraftCallbacks?
    private var draftTextBeforeCurrentDictation = ""
    private var latestRecognizedText = ""
    private var shouldAutomaticallySubmitFinalDraft = false
    private var hasFinishedCurrentDictationSession = false
    private var finalizeFallbackWorkItem: DispatchWorkItem?
    private var pendingStartRequestIdentifier = UUID()
    private var contextualKeyterms: [String] = []
    private var lastRecordedAudioPowerSampleDate = Date.distantPast
    private var activePermissionRequestTask: Task<Bool, Never>?
    /// Timestamp of the last completed permission request, used to debounce
    /// rapid follow-up requests that arrive before macOS updates its cache.
    private var lastPermissionRequestCompletedAt: Date?

    override init() {
        let transcriptionProvider = BuddyTranscriptionProviderFactory.makeDefaultProvider()
        self.transcriptionProvider = transcriptionProvider
        self.transcriptionProviderDisplayName = transcriptionProvider.displayName
        super.init()
    }

    func updateContextualKeyterms(_ contextualKeyterms: [String]) {
        self.contextualKeyterms = contextualKeyterms
    }

    func startPersistentDictationFromMicrophoneButton(
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void
    ) async {
        await startPushToTalk(
            startSource: .microphoneButton,
            currentDraftText: currentDraftText,
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText,
            shouldAutomaticallySubmitFinalDraftOnStop: false
        )
    }

    func startPushToTalkFromKeyboardShortcut(
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void
    ) async {
        await startPushToTalk(
            startSource: .keyboardShortcut,
            currentDraftText: currentDraftText,
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText,
            shouldAutomaticallySubmitFinalDraftOnStop: currentDraftText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        )
    }

    func stopPersistentDictationFromMicrophoneButton() {
        stopPushToTalk(expectedStartSource: .microphoneButton)
    }

    func stopPushToTalkFromKeyboardShortcut() {
        stopPushToTalk(expectedStartSource: .keyboardShortcut)
    }

    func cancelCurrentDictation(preserveDraftText: Bool = true) {
        pendingStartRequestIdentifier = UUID()

        guard isDictationInProgress else { return }

        finalizeFallbackWorkItem?.cancel()
        finalizeFallbackWorkItem = nil

        if preserveDraftText {
            let currentDraftText = composeDraftText(withTranscribedText: latestRecognizedText)
            draftCallbacks?.updateDraftText(currentDraftText)
        }

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.cancel()

        resetSessionState()
    }

    func requestInitialPushToTalkPermissionsIfNeeded() async {
        guard needsInitialPermissionPrompt else { return }
        guard !isDictationInProgress else { return }

        lastErrorMessage = nil
        currentPermissionProblem = nil
        isPreparingToRecord = true

        NSApplication.shared.activate(ignoringOtherApps: true)

        do {
            try await Task.sleep(for: .milliseconds(200))
        } catch {
            // If the task is cancelled while we are waiting for macOS to bring
            // the app forward, we can safely continue into the permission check.
        }

        let hasPermissions = await requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts()
        isPreparingToRecord = false

        if hasPermissions {
            lastErrorMessage = nil
        }
    }

    private func startPushToTalk(
        startSource: BuddyDictationStartSource,
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void,
        shouldAutomaticallySubmitFinalDraftOnStop: Bool
    ) async {
        guard !isDictationInProgress else { return }

        print("🎙️ BuddyDictationManager: start requested (\(startSource))")

        if needsInitialPermissionPrompt {
            print("🎙️ BuddyDictationManager: requesting initial permissions")
            NSApplication.shared.activate(ignoringOtherApps: true)

            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                // If the task is cancelled while the app is being activated,
                // we can safely continue into the permission request.
            }
        }

        let startRequestIdentifier = UUID()
        pendingStartRequestIdentifier = startRequestIdentifier

        lastErrorMessage = nil
        currentPermissionProblem = nil
        isPreparingToRecord = true

        guard await requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts() else {
            print("🎙️ BuddyDictationManager: permissions missing or denied")
            isPreparingToRecord = false
            return
        }
        guard !Task.isCancelled else {
            print("🎙️ BuddyDictationManager: start cancelled (shortcut released during permission check)")
            isPreparingToRecord = false
            return
        }
        guard pendingStartRequestIdentifier == startRequestIdentifier else {
            print("🎙️ BuddyDictationManager: start request superseded")
            isPreparingToRecord = false
            return
        }

        draftTextBeforeCurrentDictation = currentDraftText
        latestRecognizedText = ""
        draftCallbacks = BuddyDictationDraftCallbacks(
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText
        )
        activeStartSource = startSource
        shouldAutomaticallySubmitFinalDraft = shouldAutomaticallySubmitFinalDraftOnStop
        hasFinishedCurrentDictationSession = false
        isFinalizingTranscript = false
        isRecordingFromMicrophoneButton = startSource == .microphoneButton
        isRecordingFromKeyboardShortcut = startSource == .keyboardShortcut
        isKeyboardShortcutSessionActiveOrFinalizing = startSource == .keyboardShortcut
        currentAudioPowerLevel = 0
        recordedAudioPowerHistory = Array(
            repeating: Self.recordedAudioPowerHistoryBaselineLevel,
            count: Self.recordedAudioPowerHistoryLength
        )
        microphoneButtonRecordingStartedAt = nil
        lastRecordedAudioPowerSampleDate = .distantPast

        guard !Task.isCancelled else {
            print("🎙️ BuddyDictationManager: start cancelled (shortcut released before recording began)")
            resetSessionState()
            return
        }

        do {
            try await startRecognitionSession()
            guard !Task.isCancelled else {
                print("🎙️ BuddyDictationManager: start cancelled (shortcut released during session start)")
                audioEngine.stop()
                audioEngine.inputNode.removeTap(onBus: 0)
                activeTranscriptionSession?.cancel()
                resetSessionState()
                return
            }
            if startSource == .microphoneButton {
                microphoneButtonRecordingStartedAt = Date()
            }
            isPreparingToRecord = false
            print("🎙️ BuddyDictationManager: recognition session started")
        } catch {
            isPreparingToRecord = false
            lastErrorMessage = userFacingErrorMessage(
                from: error,
                fallback: "couldn't start voice input. try again."
            )
            print("❌ BuddyDictationManager: failed to start recognition session (\(transcriptionProvider.displayName)): \(error)")
            resetSessionState()
        }
    }

    private func stopPushToTalk(expectedStartSource: BuddyDictationStartSource) {
        pendingStartRequestIdentifier = UUID()

        guard activeStartSource == expectedStartSource else {
            isPreparingToRecord = false
            return
        }
        guard !isFinalizingTranscript else { return }

        print("🎙️ BuddyDictationManager: stop requested (\(expectedStartSource))")

        isRecordingFromMicrophoneButton = false
        isRecordingFromKeyboardShortcut = false
        isFinalizingTranscript = true

        let finalTranscriptFallbackDelaySeconds = activeTranscriptionSession?.finalTranscriptFallbackDelaySeconds
            ?? Self.defaultFinalTranscriptFallbackDelaySeconds

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.requestFinalTranscript()

        finalizeFallbackWorkItem?.cancel()
        let shouldSubmitFinalDraftWhenFallbackTriggers = shouldAutomaticallySubmitFinalDraft
        let fallbackWorkItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.finishCurrentDictationSessionIfNeeded(
                    shouldSubmitFinalDraft: shouldSubmitFinalDraftWhenFallbackTriggers
                )
            }
        }
        finalizeFallbackWorkItem = fallbackWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + finalTranscriptFallbackDelaySeconds,
            execute: fallbackWorkItem
        )
    }

    private func startRecognitionSession() async throws {
        activeTranscriptionSession?.cancel()
        activeTranscriptionSession = nil

        print("🎙️ BuddyDictationManager: opening transcription provider \(transcriptionProvider.displayName)")

        let activeTranscriptionSession = try await transcriptionProvider.startStreamingSession(
            keyterms: buildTranscriptionKeyterms(),
            onTranscriptUpdate: { [weak self] transcriptText in
                Task { @MainActor in
                    guard let self else { return }
                    self.latestRecognizedText = transcriptText

                    // Live mode: abort phrases fire instantly — even while TTS
                    // is playing — so "dừng / stop" always wins.
                    if self.isLiveStreamActive {
                        self.handleLivePartialTranscript(transcriptText)
                    }
                }
            },
            onFinalTranscriptReady: { [weak self] transcriptText in
                Task { @MainActor in
                    guard let self else { return }
                    self.latestRecognizedText = transcriptText

                    // Live stream: the VAD cut an utterance and is waiting for
                    // this flush — hand it to the pipeline (which restarts the
                    // session). Must run before the push-to-talk branch below.
                    if self.liveIsFinalizingUtterance {
                        if Self.isLiveStopCommand(transcriptText) {
                            self.liveIsFinalizingUtterance = false
                            self.liveFinalizeTimeoutWorkItem?.cancel()
                            self.liveFinalizeTimeoutWorkItem = nil
                            self.handleLiveStopCommandDetected()
                            self.restartLiveSession()
                            return
                        }
                        self.deliverLiveUtterance(finalTranscriptText: transcriptText)
                        return
                    }

                    if self.isFinalizingTranscript {
                        self.finishCurrentDictationSessionIfNeeded(
                            shouldSubmitFinalDraft: self.shouldAutomaticallySubmitFinalDraft
                        )
                    }
                }
            },
            onError: { [weak self] error in
                Task { @MainActor in
                    self?.handleRecognitionError(error)
                }
            }
        )

        self.activeTranscriptionSession = activeTranscriptionSession
        print("🎙️ BuddyDictationManager: provider ready, starting audio engine")

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.activeTranscriptionSession?.appendAudioBuffer(buffer)
            self?.updateAudioPowerLevel(from: buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
    }

    private func handleRecognitionError(_ error: Error) {
        if hasFinishedCurrentDictationSession {
            return
        }

        // Live stream: never tear down the always-on session — log, restart
        // (delivering an empty utterance when one was being finalized), and
        // keep listening. cancelCurrentDictation here would silently kill
        // live mode.
        if isLiveStreamActive {
            print("❌ Live stream transcription error (\(transcriptionProvider.displayName)): \(error)")
            lastErrorMessage = userFacingErrorMessage(
                from: error,
                fallback: "live transcription hiccuped — still listening."
            )
            if liveIsFinalizingUtterance {
                deliverLiveUtterance(finalTranscriptText: nil)
            } else {
                restartLiveSession()
            }
            return
        }

        if isFinalizingTranscript && !latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finishCurrentDictationSessionIfNeeded(
                shouldSubmitFinalDraft: shouldAutomaticallySubmitFinalDraft
            )
        } else {
            print("❌ Buddy dictation error (\(transcriptionProvider.displayName)): \(error)")
            lastErrorMessage = userFacingErrorMessage(
                from: error,
                fallback: "couldn't transcribe that. try again."
            )
            cancelCurrentDictation(preserveDraftText: false)
        }
    }

    private func finishCurrentDictationSessionIfNeeded(shouldSubmitFinalDraft: Bool) {
        guard !hasFinishedCurrentDictationSession else { return }
        hasFinishedCurrentDictationSession = true

        finalizeFallbackWorkItem?.cancel()
        finalizeFallbackWorkItem = nil

        let finalDraftText = composeDraftText(withTranscribedText: latestRecognizedText)
        let finalTranscriptText = latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentDraftCallbacks = draftCallbacks

        if !shouldSubmitFinalDraft && !finalDraftText.isEmpty {
            currentDraftCallbacks?.updateDraftText(finalDraftText)
        }

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.cancel()

        resetSessionState()

        guard shouldSubmitFinalDraft else { return }
        guard !finalTranscriptText.isEmpty else { return }

        currentDraftCallbacks?.submitDraftText(finalDraftText)
    }

    private func composeDraftText(withTranscribedText transcribedText: String) -> String {
        let trimmedTranscriptText = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedTranscriptText.isEmpty else {
            return draftTextBeforeCurrentDictation
        }

        let trimmedExistingDraftText = draftTextBeforeCurrentDictation
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedExistingDraftText.isEmpty else {
            return trimmedTranscriptText
        }

        if draftTextBeforeCurrentDictation.hasSuffix(" ") || draftTextBeforeCurrentDictation.hasSuffix("\n") {
            return draftTextBeforeCurrentDictation + trimmedTranscriptText
        }

        return draftTextBeforeCurrentDictation + " " + trimmedTranscriptText
    }

    private func resetSessionState() {
        pendingStartRequestIdentifier = UUID()
        activeTranscriptionSession = nil
        draftCallbacks = nil
        activeStartSource = nil
        draftTextBeforeCurrentDictation = ""
        latestRecognizedText = ""
        shouldAutomaticallySubmitFinalDraft = false
        hasFinishedCurrentDictationSession = false
        isPreparingToRecord = false
        isRecordingFromMicrophoneButton = false
        isRecordingFromKeyboardShortcut = false
        isKeyboardShortcutSessionActiveOrFinalizing = false
        isFinalizingTranscript = false
        currentAudioPowerLevel = 0
        recordedAudioPowerHistory = Array(
            repeating: Self.recordedAudioPowerHistoryBaselineLevel,
            count: Self.recordedAudioPowerHistoryLength
        )
        microphoneButtonRecordingStartedAt = nil
        lastRecordedAudioPowerSampleDate = .distantPast
    }

    private func buildTranscriptionKeyterms() -> [String] {
        let baseKeyterms = [
            "makesomething",
            "Learning Buddy",
            "Codex",
            "Claude",
            "Anthropic",
            "OpenAI",
            "SwiftUI",
            "Xcode",
            "Vercel",
            "Next.js",
            "localhost"
        ]

        let combinedKeyterms = baseKeyterms + contextualKeyterms
        var uniqueNormalizedKeyterms = Set<String>()
        var orderedKeyterms: [String] = []

        for keyterm in combinedKeyterms {
            let trimmedKeyterm = keyterm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKeyterm.isEmpty else { continue }

            let normalizedKeyterm = trimmedKeyterm.lowercased()
            if uniqueNormalizedKeyterms.contains(normalizedKeyterm) {
                continue
            }

            uniqueNormalizedKeyterms.insert(normalizedKeyterm)
            orderedKeyterms.append(trimmedKeyterm)
        }

        return orderedKeyterms
    }

    private func updateAudioPowerLevel(from audioBuffer: AVAudioPCMBuffer) {
        guard let channelData = audioBuffer.floatChannelData else { return }

        let channelSamples = channelData[0]
        let frameCount = Int(audioBuffer.frameLength)
        guard frameCount > 0 else { return }

        var summedSquares: Float = 0
        for sampleIndex in 0..<frameCount {
            let sample = channelSamples[sampleIndex]
            summedSquares += sample * sample
        }

        let rootMeanSquare = sqrt(summedSquares / Float(frameCount))
        let boostedLevel = min(max(rootMeanSquare * 10.2, 0), 1)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            let smoothedAudioPowerLevel = max(
                CGFloat(boostedLevel),
                self.currentAudioPowerLevel * 0.72
            )
            self.currentAudioPowerLevel = smoothedAudioPowerLevel

            let now = Date()
            if now.timeIntervalSince(self.lastRecordedAudioPowerSampleDate)
                >= Self.recordedAudioPowerHistorySampleIntervalSeconds {
                self.lastRecordedAudioPowerSampleDate = now
                self.appendRecordedAudioPowerSample(
                    max(CGFloat(boostedLevel), Self.recordedAudioPowerHistoryBaselineLevel)
                )
            }

            // Live stream VAD: every buffer's RMS feeds the silence-cut state
            // machine when always-on listening is enabled.
            self.processLiveVADSample(level: boostedLevel)
        }
    }

    private func appendRecordedAudioPowerSample(_ audioPowerSample: CGFloat) {
        var updatedRecordedAudioPowerHistory = recordedAudioPowerHistory
        updatedRecordedAudioPowerHistory.append(audioPowerSample)

        if updatedRecordedAudioPowerHistory.count > Self.recordedAudioPowerHistoryLength {
            updatedRecordedAudioPowerHistory.removeFirst(
                updatedRecordedAudioPowerHistory.count - Self.recordedAudioPowerHistoryLength
            )
        }

        recordedAudioPowerHistory = updatedRecordedAudioPowerHistory
    }

    // MARK: - Live Stream Mode

    /// True while the always-on listening session is running. In this mode
    /// the mic never waits for a keybind: speech is detected by VAD, cut on
    /// a pause, and each utterance is handed to the companion pipeline.
    @Published private(set) var isLiveStreamActive = false

    /// True while live VAD currently detects speech — drives the "listening"
    /// visual state without any key being held.
    @Published private(set) var isLiveSpeaking = false

    /// Live VAD tuning. Speech = a sample above the threshold; an utterance
    /// is cut after a short pause (Skydive-like: act as soon as the user
    /// finishes a command), or when the partial transcript looks complete
    /// and stays stable. Hard cap keeps rambling from queueing forever.
    /// Suppression (TTS playing) pauses command delivery so the buddy never
    /// re-queues its own voice — but stop phrases are still honored from
    /// partial transcripts during suppression.
    private static let liveSpeechThresholdLevel: CGFloat = 0.05
    private static let liveSilenceCutSeconds: TimeInterval = 0.45
    private static let liveMaxUtteranceSeconds: TimeInterval = 20
    /// If the partial transcript stops changing for this long and looks like
    /// a finished command, cut without waiting for a full silence window.
    private static let liveStableTranscriptCutSeconds: TimeInterval = 0.35
    /// Upper bound for waiting on a batch provider's final transcript after a
    /// VAD cut (see cutLiveUtterance). Keeps dead air bounded if the STT
    /// server stalls — listening restarts and the next utterance still works.
    private static let liveFinalizeTimeoutSeconds: TimeInterval = 6

    /// Phrases that immediately abort whatever the AI is doing (live mode).
    private static let liveStopPhrases: [String] = [
        "stop", "dừng", "dừng lại", "dung lai", "thôi", "thoi",
        "đừng", "dung", "hủy", "huy", "cancel", "halt", "enough",
        "ngừng", "ngung", "im đi", "im di", "cút", "cut",
    ]

    private var liveOnUtterance: ((String) -> Void)?
    private var liveOnSpeechStateChange: ((Bool) -> Void)?
    private var liveOnStopCommand: (() -> Void)?
    private var liveIsSuppressed: (() -> Bool)?
    private var liveSpeechInProgress = false
    private var liveSpeechStartedAt: Date?
    private var liveSilenceStartedAt: Date?
    private var liveWasSuppressed = false
    /// True between a VAD cut and the batch provider's final transcript
    /// arriving (or the timeout firing). Guards against double cuts and
    /// against restarting the session while the flush is in flight.
    private var liveIsFinalizingUtterance = false
    private var liveFinalizeTimeoutWorkItem: DispatchWorkItem?
    private var liveLastPartialTranscript = ""
    private var livePartialLastChangedAt: Date?

    /// Starts continuous listening. Callbacks:
    /// - isSuppressed: polled per audio sample — true while TTS is playing so
    ///   the buddy doesn't transcribe itself into a new command.
    /// - onSpeechStateChange: speech detection toggled (drives listening UI).
    /// - onUtterance: a complete utterance was cut (silence / stable transcript).
    /// - onStopCommand: user said stop / dừng — abort AI immediately.
    func startLiveStream(
        isSuppressed: @escaping () -> Bool,
        onSpeechStateChange: @escaping (Bool) -> Void,
        onUtterance: @escaping (String) -> Void,
        onStopCommand: @escaping () -> Void = {}
    ) async {
        guard !isLiveStreamActive else { return }

        guard await requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts() else {
            print("🎙️ Live stream: permissions missing")
            lastErrorMessage = "microphone permission is required for live listening."
            return
        }

        liveIsSuppressed = isSuppressed
        liveOnSpeechStateChange = onSpeechStateChange
        liveOnUtterance = onUtterance
        liveOnStopCommand = onStopCommand
        liveSpeechInProgress = false
        liveSpeechStartedAt = nil
        liveSilenceStartedAt = nil
        liveWasSuppressed = false
        liveIsFinalizingUtterance = false
        liveLastPartialTranscript = ""
        livePartialLastChangedAt = nil
        liveFinalizeTimeoutWorkItem?.cancel()
        liveFinalizeTimeoutWorkItem = nil
        isLiveStreamActive = true

        await openLiveSession()
    }

    /// Stops continuous listening and tears the audio session down.
    func stopLiveStream() {
        guard isLiveStreamActive else { return }
        isLiveStreamActive = false
        setLiveSpeaking(false)
        liveOnUtterance = nil
        liveOnSpeechStateChange = nil
        liveOnStopCommand = nil
        liveIsSuppressed = nil
        liveSpeechInProgress = false
        liveSpeechStartedAt = nil
        liveSilenceStartedAt = nil
        liveWasSuppressed = false
        liveIsFinalizingUtterance = false
        liveLastPartialTranscript = ""
        livePartialLastChangedAt = nil
        liveFinalizeTimeoutWorkItem?.cancel()
        liveFinalizeTimeoutWorkItem = nil

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.cancel()
        activeTranscriptionSession = nil
        print("🎙️ Live stream: stopped")
    }

    /// True when the transcript is primarily an abort command (short utterances
    /// only — avoids killing a long ask that happens to contain "stop/dừng").
    static func isLiveStopCommand(_ rawText: String) -> Bool {
        let normalized = rawText
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        let tokens = normalized
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        // "dừng lại", "hey stop", "thôi đi" — keep this tight so TTS echo
        // or a longer sentence doesn't false-trigger.
        guard !tokens.isEmpty, tokens.count <= 4 else { return false }

        let compact = tokens.joined(separator: " ")
        for phrase in liveStopPhrases {
            let phraseNormalized = phrase
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .lowercased()
            if compact == phraseNormalized { return true }
            if compact.hasSuffix(phraseNormalized) {
                let prefix = compact.dropLast(phraseNormalized.count)
                    .trimmingCharacters(in: .whitespaces)
                // Allow a short vocative ("ơi dừng", "hey stop") only.
                if prefix.isEmpty || prefix.split(separator: " ").count <= 1 {
                    return true
                }
            }
        }
        return false
    }

    private func openLiveSession() async {
        guard isLiveStreamActive else { return }
        latestRecognizedText = ""
        do {
            try await startRecognitionSession()
            print("🎙️ Live stream: session listening")
        } catch {
            print("❌ Live stream: failed to start session: \(error)")
            lastErrorMessage = "couldn't start live listening. toggle it off and on again."
            stopLiveStream()
        }
    }

    /// Cuts the current utterance and hands it to the pipeline. Streaming
    /// providers (Apple/AssemblyAI) already have the text — deliver it right
    /// away. Batch providers (Whisper/OpenAI) only produce text after their
    /// buffered audio is flushed, so restart the delivery: request the final
    /// transcript and wait for onFinalTranscriptReady (see deliverLiveUtterance).
    /// Restarting the session BEFORE the flush would cancel the in-flight
    /// upload and drop the utterance — the bug behind "live listens, then
    /// goes idle, never acts".
    /// Inspects every partial live transcript for stop phrases. Stable-command
    /// early cuts are driven from the VAD tick (maybeCutOnStableLiveTranscript).
    private func handleLivePartialTranscript(_ transcriptText: String) {
        let trimmed = transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if Self.isLiveStopCommand(trimmed) {
            handleLiveStopCommandDetected()
            // Clear the partial so we don't also deliver it as an utterance.
            latestRecognizedText = ""
            liveLastPartialTranscript = ""
            livePartialLastChangedAt = nil
            liveSpeechInProgress = false
            liveSpeechStartedAt = nil
            liveSilenceStartedAt = nil
            setLiveSpeaking(false)
            restartLiveSession()
            return
        }

        // Keep the stable-cut tracker in sync as STT revises the partial.
        if trimmed != liveLastPartialTranscript {
            liveLastPartialTranscript = trimmed
            livePartialLastChangedAt = Date()
        }
    }

    private func handleLiveStopCommandDetected() {
        print("🛑 Live stream: stop command heard — aborting AI")
        liveOnStopCommand?()
    }

    /// Heuristic: short imperative / how-to utterances that are ready to run
    /// without waiting out the full silence window.
    private static func looksLikeFinishedLiveCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return false }
        if trimmed.hasSuffix(".") || trimmed.hasSuffix("!") || trimmed.hasSuffix("?") {
            return true
        }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).count
        // Enough content that a pause is likely the end of the ask.
        return words >= 3
    }

    private func cutLiveUtterance() {
        // A batch provider's final transcript is still in flight — speech
        // during this window belongs to the NEXT utterance, don't cut again.
        guard !liveIsFinalizingUtterance else { return }

        liveSpeechInProgress = false
        liveSpeechStartedAt = nil
        liveSilenceStartedAt = nil
        liveLastPartialTranscript = ""
        livePartialLastChangedAt = nil
        setLiveSpeaking(false)

        let interimText = latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Stop phrases must never reach the LLM as a normal request.
        if Self.isLiveStopCommand(interimText) {
            handleLiveStopCommandDetected()
            restartLiveSession()
            return
        }

        guard interimText.isEmpty else {
            let utterance = interimText
            let callback = liveOnUtterance
            restartLiveSession()
            callback?(utterance)
            return
        }

        liveIsFinalizingUtterance = true
        activeTranscriptionSession?.requestFinalTranscript()

        // Live mode shouldn't freeze listening for long: cap the wait well
        // under the push-to-talk fallback (Whisper reports 30s for long holds,
        // but live utterances are short clips that finish in ~2s).
        let finalizeTimeout = min(
            activeTranscriptionSession?.finalTranscriptFallbackDelaySeconds
                ?? Self.liveFinalizeTimeoutSeconds,
            Self.liveFinalizeTimeoutSeconds
        )
        let finalizeTimeoutWorkItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.deliverLiveUtterance(finalTranscriptText: nil)
            }
        }
        liveFinalizeTimeoutWorkItem = finalizeTimeoutWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + finalizeTimeout, execute: finalizeTimeoutWorkItem)

        print("🎙️ Live stream: utterance cut — waiting up to \(String(format: "%.1f", finalizeTimeout))s for the final transcript")
    }

    /// Hands a finished live utterance to the pipeline and reopens the session.
    /// Runs on the main actor (the final-transcript callback and the timeout
    /// both hop there). The liveIsFinalizingUtterance flag makes this
    /// idempotent: whichever of {final transcript, timeout} arrives first wins.
    private func deliverLiveUtterance(finalTranscriptText: String?) {
        guard liveIsFinalizingUtterance else { return }
        liveFinalizeTimeoutWorkItem?.cancel()
        liveFinalizeTimeoutWorkItem = nil
        liveIsFinalizingUtterance = false

        let utterance = (finalTranscriptText ?? latestRecognizedText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        latestRecognizedText = ""

        let callback = liveOnUtterance
        restartLiveSession()

        guard !utterance.isEmpty else {
            print("🎙️ Live stream: no transcript in time — listening restarted")
            return
        }
        callback?(utterance)
    }

    /// Reopens the transcription session mid-stream (clean slate per utterance).
    private func restartLiveSession() {
        guard isLiveStreamActive else { return }
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        activeTranscriptionSession?.cancel()
        activeTranscriptionSession = nil
        latestRecognizedText = ""

        Task { @MainActor [weak self] in
            await self?.openLiveSession()
        }
    }

    private func setLiveSpeaking(_ speaking: Bool) {
        guard isLiveSpeaking != speaking else { return }
        isLiveSpeaking = speaking
        liveOnSpeechStateChange?(speaking)
    }

    /// VAD state machine, fed one RMS sample per audio buffer while live mode
    /// is active. Runs on the main actor (called from updateAudioPowerLevel).
    private func processLiveVADSample(level: Float) {
        guard isLiveStreamActive else { return }

        // Buddy is talking — don't transcribe our own voice. Pause VAD and
        // wait for playback to end; any text heard during playback is dropped
        // when suppression lifts (session restart clears the transcript).
        if liveIsSuppressed?() == true {
            liveWasSuppressed = true
            liveSpeechInProgress = false
            liveSpeechStartedAt = nil
            liveSilenceStartedAt = nil
            setLiveSpeaking(false)
            return
        }

        // Suppression just lifted — TTS finished. Restart for a clean slate.
        // Skip the restart while an utterance flush is in flight: restarting
        // here would cancel the final transcript we're waiting on.
        if liveWasSuppressed {
            liveWasSuppressed = false
            if !liveIsFinalizingUtterance {
                restartLiveSession()
            }
            return
        }

        let now = Date()

        if level >= Float(Self.liveSpeechThresholdLevel) {
            liveSilenceStartedAt = nil
            if !liveSpeechInProgress {
                liveSpeechInProgress = true
                liveSpeechStartedAt = now
                setLiveSpeaking(true)
            } else if let startedAt = liveSpeechStartedAt,
                      now.timeIntervalSince(startedAt) >= Self.liveMaxUtteranceSeconds {
                // Hard cap — cut regardless of ongoing speech.
                cutLiveUtterance()
            } else {
                // While speech is ongoing, also honor a stable finished command
                // (partial STT stopped updating) so we act before a long pause.
                maybeCutOnStableLiveTranscript(now: now)
            }
        } else if liveSpeechInProgress {
            if liveSilenceStartedAt == nil {
                liveSilenceStartedAt = now
            } else if let silenceStartedAt = liveSilenceStartedAt,
                      now.timeIntervalSince(silenceStartedAt) >= Self.liveSilenceCutSeconds {
                // Speech followed by a real pause — that's an utterance.
                cutLiveUtterance()
            } else {
                maybeCutOnStableLiveTranscript(now: now)
            }
        }
    }

    /// Cuts when the partial transcript hasn't changed for the stable window
    /// and looks like a finished ask — checked from the VAD tick so we don't
    /// depend on STT re-emitting the same string.
    private func maybeCutOnStableLiveTranscript(now: Date) {
        guard !liveIsFinalizingUtterance else { return }
        let trimmed = latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if liveLastPartialTranscript != trimmed {
            liveLastPartialTranscript = trimmed
            livePartialLastChangedAt = now
            return
        }
        guard let changedAt = livePartialLastChangedAt,
              now.timeIntervalSince(changedAt) >= Self.liveStableTranscriptCutSeconds,
              Self.looksLikeFinishedLiveCommand(trimmed) else {
            return
        }
        print("🎙️ Live stream: early cut on stable command — \"\(trimmed)\"")
        cutLiveUtterance()
    }

    private func requestMicrophoneAndSpeechPermissionsIfNeeded() async -> Bool {
        let hasMicrophonePermission = await requestMicrophonePermissionIfNeeded()
        guard hasMicrophonePermission else {
            lastErrorMessage = "microphone permission is required for push to talk."
            return false
        }

        guard transcriptionProvider.requiresSpeechRecognitionPermission else {
            return true
        }

        let hasSpeechRecognitionPermission = await requestSpeechRecognitionPermissionIfNeeded()
        guard hasSpeechRecognitionPermission else {
            lastErrorMessage = "speech recognition permission is required for push to talk."
            return false
        }

        return true
    }

    /// macOS can show the microphone/speech sheet again if we accidentally fan out
    /// multiple permission requests before the first one finishes. We keep exactly
    /// one in-flight request task so rapid repeat presses all await the same result.
    ///
    /// After the task completes, we skip re-requesting for a short cooldown period
    /// so macOS has time to update its authorization cache. This prevents the
    /// permission dialog from popping up again on rapid follow-up presses.
    private func requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts() async -> Bool {
        // If a permission request is already in-flight, reuse it.
        if let activePermissionRequestTask {
            return await activePermissionRequestTask.value
        }

        // If we just finished a permission request very recently, skip re-requesting.
        // macOS can briefly report .notDetermined even after the user tapped Allow,
        // so we trust the cached result for a short window.
        if let lastPermissionRequestCompletedAt,
           Date().timeIntervalSince(lastPermissionRequestCompletedAt) < 1.0 {
            return AVCaptureDevice.authorizationStatus(for: .audio) != .denied
                && AVCaptureDevice.authorizationStatus(for: .audio) != .restricted
        }

        let permissionRequestTask = Task { @MainActor in
            await self.requestMicrophoneAndSpeechPermissionsIfNeeded()
        }

        activePermissionRequestTask = permissionRequestTask

        let hasPermissions = await permissionRequestTask.value
        activePermissionRequestTask = nil
        lastPermissionRequestCompletedAt = Date()
        return hasPermissions
    }

    private func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            currentPermissionProblem = nil
            return true
        case .notDetermined:
            let isGranted = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { isGranted in
                    continuation.resume(returning: isGranted)
                }
            }
            currentPermissionProblem = isGranted ? nil : .microphoneAccessDenied
            return isGranted
        case .denied, .restricted:
            currentPermissionProblem = .microphoneAccessDenied
            return false
        @unknown default:
            currentPermissionProblem = .microphoneAccessDenied
            return false
        }
    }

    private func requestSpeechRecognitionPermissionIfNeeded() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            currentPermissionProblem = nil
            return true
        case .notDetermined:
            let isGranted = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { authorizationStatus in
                    continuation.resume(returning: authorizationStatus == .authorized)
                }
            }
            currentPermissionProblem = isGranted ? nil : .speechRecognitionDenied
            return isGranted
        case .denied, .restricted:
            currentPermissionProblem = .speechRecognitionDenied
            return false
        @unknown default:
            currentPermissionProblem = .speechRecognitionDenied
            return false
        }
    }

    func openRelevantPrivacySettings() {
        let settingsURLString: String

        switch currentPermissionProblem {
        case .microphoneAccessDenied:
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .speechRecognitionDenied:
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
        case nil:
            settingsURLString = "x-apple.systempreferences:com.apple.preference.security"
        }

        guard let settingsURL = URL(string: settingsURLString) else { return }
        NSWorkspace.shared.open(settingsURL)
    }

    private func userFacingErrorMessage(from error: Error, fallback: String) -> String {
        if let localizedError = error as? LocalizedError,
           let errorDescription = localizedError.errorDescription?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !errorDescription.isEmpty {
            return errorDescription
        }

        let errorDescription = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !errorDescription.isEmpty,
           errorDescription != "The operation couldn’t be completed." {
            return errorDescription
        }

        return fallback
    }
}
