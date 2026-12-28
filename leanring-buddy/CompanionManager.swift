//
//  CompanionManager.swift
//  leanring-buddy
//
//  Central state manager for the companion voice mode. Owns the push-to-talk
//  pipeline (dictation manager + global shortcut monitor + overlay) and
//  exposes observable voice state for the panel UI.
//

import AVFoundation
import Combine
import Foundation
import PostHog
import ScreenCaptureKit
import SwiftUI

enum CompanionVoiceState {
    case idle
    case listening
    case processing
    case responding
}

@MainActor
final class CompanionManager: ObservableObject {
    @Published private(set) var voiceState: CompanionVoiceState = .idle {
        didSet {
            guard oldValue != voiceState else { return }
            AIDebugLog.shared.log(.stage, "state: \(oldValue) → \(voiceState)")
        }
    }
    @Published private(set) var lastTranscript: String?
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var hasAccessibilityPermission = false
    @Published private(set) var hasScreenRecordingPermission = false
    @Published private(set) var hasMicrophonePermission = false
    @Published private(set) var hasScreenContentPermission = false

    /// Screen location (global AppKit coords) of a detected UI element the
    /// buddy should fly to and point at. Parsed from Claude's response;
    /// observed by BlueCursorView to trigger the flight animation.
    @Published var detectedElementScreenLocation: CGPoint?
    /// The display frame (global AppKit coords) of the screen the detected
    /// element is on, so BlueCursorView knows which screen overlay should animate.
    @Published var detectedElementDisplayFrame: CGRect?
    /// Custom speech bubble text for the pointing animation. When set,
    /// BlueCursorView uses this instead of a random pointer phrase.
    @Published var detectedElementBubbleText: String?

    /// When true, the buddy stays pointing at the target (no auto fly-back)
    /// until the guided session advances or is cancelled. Observed by OverlayWindow.
    @Published var shouldHoldGuidedPointing: Bool = false

    /// Reply text shown as a bubble next to the buddy when Talk back is Text only.
    @Published var buddyResponseText: String = ""
    @Published var isShowingBuddyResponseText: Bool = false

    // MARK: - Onboarding Video State (shared across all screen overlays)

    @Published var onboardingVideoPlayer: AVPlayer?
    @Published var showOnboardingVideo: Bool = false
    @Published var onboardingVideoOpacity: Double = 0.0
    private var onboardingVideoEndObserver: NSObjectProtocol?
    private var onboardingDemoTimeObserver: Any?

    // MARK: - Onboarding Prompt Bubble

    /// Text streamed character-by-character on the cursor after the onboarding video ends.
    @Published var onboardingPromptText: String = ""
    @Published var onboardingPromptOpacity: Double = 0.0
    @Published var showOnboardingPrompt: Bool = false

    // MARK: - Onboarding Music

    private var onboardingMusicPlayer: AVAudioPlayer?
    private var onboardingMusicFadeTimer: Timer?

    let buddyDictationManager = BuddyDictationManager()
    let globalPushToTalkShortcutMonitor = GlobalPushToTalkShortcutMonitor()
    let overlayWindowManager = OverlayWindowManager()
    // Response text is now displayed inline on the cursor overlay via
    // streamingResponseText, so no separate response overlay manager is needed.

    /// Bundled local worker proxy (TTS still routes here; LLM traffic now
    /// follows the provider the user picked in AI Provider Settings).
    /// Base URL of the bundled worker (proxies ElevenLabs when the user has
    /// no key saved). Internal so VoiceTTSSpeaker can build the proxy client.
    static let workerBaseURL = "http://127.0.0.1:8787"

    private var cachedLLMClient: ClaudeAPI?
    private var cachedLLMClientConfigKey = ""

    /// LLM client, rebuilt whenever the provider configuration changes
    /// (kind, endpoint, model, or secret). The model + secret the user
    /// configured in Settings drive every request the agent makes — nothing
    /// is baked into the binary.
    var claudeAPI: ClaudeAPI {
        let configKey = AIProviderSettings.shared.llmClientConfigKey
        if cachedLLMClient == nil || cachedLLMClientConfigKey != configKey {
            let client = AIProviderSettings.shared.makeLLMClient()
            cachedLLMClient = client
            cachedLLMClientConfigKey = configKey
        }
        return cachedLLMClient!
    }

    /// Routes every spoken response through the TTS engine the user picked
    /// in the panel's Voice section (ElevenLabs / own server / automatic).
    private lazy var ttsSpeaker = VoiceTTSSpeaker()

    /// Conversation history so Claude remembers prior exchanges within a session.
    /// Each entry is the user's transcript and Claude's response.
    private var conversationHistory: [(userTranscript: String, assistantResponse: String)] = []

    /// The currently running AI response task, if any. Cancelled when the user
    /// speaks again so a new response can begin immediately.
    private var currentResponseTask: Task<Void, Never>?

    /// The detached automation burst (action execution + verification loop).
    /// Deliberately separate from currentResponseTask — it outlives it so
    /// actions and speech run concurrently — but double-tap Esc cancels it
    /// too, stopping the AI mid-click/mid-type.
    private var automationTask: Task<Void, Never>?

    private var shortcutTransitionCancellable: AnyCancellable?
    private var doubleEscapeCancellable: AnyCancellable?
    private var voiceStateCancellable: AnyCancellable?
    private var audioPowerCancellable: AnyCancellable?
    private var accessibilityCheckTimer: Timer?
    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    /// Scheduled hide for transient cursor mode — cancelled if the user
    /// speaks again before the delay elapses.
    private var transientHideTask: Task<Void, Never>?

    /// Auto-hide for the Text-only response bubble on the buddy.
    private var buddyResponseHideTask: Task<Void, Never>?

    // MARK: - Guided (buddy-flying) session

    /// True while a multi-step teaching session is waiting for the user to
    /// move toward / interact with the pointed control before the next step.
    private var isGuidedSessionActive = false
    /// The user's original how-to goal, kept so follow-up steps stay on mission.
    private var guidedSessionGoal: String?
    /// AppKit global location the buddy is currently pointing at (for proximity).
    private var guidedWaitTargetLocation: CGPoint?
    /// Polls mouse proximity / nearby clicks without burning LLM tokens.
    private var guidedProximityTimer: Timer?
    /// Prevents double-firing an advance from the same point target.
    private var guidedAdvanceInFlight = false
    /// Radius (display points) around the pointed target that counts as "user arrived".
    private static let guidedProximityRadiusPoints: CGFloat = 72

    /// True when all three required permissions (accessibility, screen recording,
    /// microphone) are granted. Used by the panel to show a single "all good" state.
    var allPermissionsGranted: Bool {
        hasAccessibilityPermission && hasScreenRecordingPermission && hasMicrophonePermission && hasScreenContentPermission
    }

    /// Whether the blue cursor overlay is currently visible on screen.
    /// Used by the panel to show accurate status text ("Active" vs "Ready").
    @Published private(set) var isOverlayVisible: Bool = false

    /// The LLM model used for voice responses. Mirrors the active provider's
    /// model from AI Provider Settings (persisted to UserDefaults).
    @Published var selectedModel: String = AIProviderSettings.shared.model(for: AIProviderSettings.shared.activeKind)

    func setSelectedModel(_ model: String) {
        selectedModel = model
        UserDefaults.standard.set(model, forKey: "selectedClaudeModel")
        // Persist onto the active provider so the `claudeAPI` rebuild picks
        // it up on the next request.
        AIProviderSettings.shared.setModel(model, for: AIProviderSettings.shared.activeKind)
    }

    // MARK: - Chat Bar (typed messages to the AI)

    /// Whether the floating chat bar is currently on screen. Toggled by the
    /// chat bar shortcut (default option + shift) and from the panel.
    @Published private(set) var isChatBarVisible = false

    /// Text currently typed in the chat bar. Owned here so the panel could
    /// also drive it and so state survives hide/show.
    @Published var chatBarInputText = ""

    private var chatBarWindow: BuddyChatBarWindow?
    private var chatBarToggleCancellable: AnyCancellable?

    /// User preference for whether the Clicky cursor should be shown.
    /// When toggled off, the overlay is hidden and push-to-talk is disabled.
    /// Persisted to UserDefaults so the choice survives app restarts.
    @Published var isClickyCursorEnabled: Bool = UserDefaults.standard.object(forKey: "isClickyCursorEnabled") == nil
        ? true
        : UserDefaults.standard.bool(forKey: "isClickyCursorEnabled")

    /// Executes computer-control actions (click/type/key/scroll/open/url/draw)
    /// parsed from Claude's action tags.
    let actionExecutor = CompanionActionExecutor()

    /// User preference for whether Claude may control the computer
    /// (mouse, keyboard, launching apps). Persisted; on by default.
    @Published var isAutomationEnabled: Bool = UserDefaults.standard.object(forKey: "isAutomationEnabled") == nil
        ? true
        : UserDefaults.standard.bool(forKey: "isAutomationEnabled")

    func setAutomationEnabled(_ enabled: Bool) {
        isAutomationEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isAutomationEnabled")
    }

    // MARK: - Live Stream (always-on listening)

    /// Live stream mode: the mic is always on and the push-to-talk keybind is
    /// not needed. Speech is cut into utterances by silence detection and each
    /// utterance flows through the exact same pipeline as push-to-talk —
    /// fresh screenshot(s) → LLM → spoken reply → action tags. "Live share
    /// screen": every utterance sends what's currently on the user's screen.
    @Published var isLiveStreamEnabled: Bool = UserDefaults.standard.object(forKey: "isLiveStreamEnabled") == nil
        ? false
        : UserDefaults.standard.bool(forKey: "isLiveStreamEnabled")

    func setLiveStreamEnabled(_ enabled: Bool) {
        isLiveStreamEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isLiveStreamEnabled")

        if enabled {
            startLiveStreamMode()
        } else {
            buddyDictationManager.stopLiveStream()
            AIDebugLog.shared.log(.stage, "live stream off — back to push-to-talk")
            if currentResponseTask == nil {
                voiceState = .idle
                scheduleTransientHideIfNeeded()
            }
        }
    }

    private func startLiveStreamMode() {
        AIDebugLog.shared.log(.stage, "live stream on — continuous listening, no keybind needed")
        print("🎙️ Live stream: starting continuous listening")

        // Keep the cursor overlay visible while live — the listening state
        // and responses display there.
        if !isOverlayVisible && isClickyCursorEnabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }

        Task { @MainActor in
            await buddyDictationManager.startLiveStream(
                isSuppressed: { [weak self] in
                    // While the buddy speaks / acts, don't queue a new command
                    // from its own voice — stop phrases still interrupt via
                    // onStopCommand (checked on every partial transcript).
                    guard let self else { return true }
                    return self.ttsSpeaker.isPlaying
                        || self.voiceState == .processing
                        || self.voiceState == .responding
                        || self.automationTask != nil
                },
                onSpeechStateChange: { [weak self] speaking in
                    guard let self else { return }
                    guard self.voiceState != .responding else { return }
                    guard self.voiceState != .processing else { return }
                    self.voiceState = speaking ? .listening : .idle
                },
                onUtterance: { [weak self] utterance in
                    guard let self else { return }
                    if BuddyDictationManager.isLiveStopCommand(utterance) {
                        self.stopAIResponse()
                        return
                    }
                    self.lastTranscript = utterance
                    print("🎙️ Live utterance: \(utterance)")
                    AIDebugLog.shared.log(.user, "[live] \(utterance)")
                    ClickyAnalytics.trackUserMessageSent(transcript: utterance)
                    // Same pipeline as push-to-talk: screenshot → LLM → reply.
                    // Fires as soon as VAD / stable-transcript cuts — no keybind.
                    self.sendTranscriptToClaudeWithScreenshot(transcript: utterance)
                },
                onStopCommand: { [weak self] in
                    self?.stopAIResponse()
                }
            )

            // Toggle may have been switched off while the async start was
            // awaiting permissions — tear down again in that case.
            if !self.isLiveStreamEnabled {
                self.buddyDictationManager.stopLiveStream()
            }
        }
    }

    func setClickyCursorEnabled(_ enabled: Bool) {
        isClickyCursorEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isClickyCursorEnabled")
        transientHideTask?.cancel()
        transientHideTask = nil

        if enabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        } else {
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        }
    }

    /// Whether the user has completed onboarding at least once. Persisted
    /// to UserDefaults so the Start button only appears on first launch.
    var hasCompletedOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") }
        set { UserDefaults.standard.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    /// Whether the user has submitted their email during onboarding.
    @Published var hasSubmittedEmail: Bool = UserDefaults.standard.bool(forKey: "hasSubmittedEmail")

    /// Submits the user's email to FormSpark and identifies them in PostHog.
    func submitEmail(_ email: String) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty else { return }

        hasSubmittedEmail = true
        UserDefaults.standard.set(true, forKey: "hasSubmittedEmail")

        // Identify user in PostHog
        PostHogSDK.shared.identify(trimmedEmail, userProperties: [
            "email": trimmedEmail
        ])

        // Submit to FormSpark
        Task {
            var request = URLRequest(url: URL(string: "https://submit-form.com/RWbGJxmIs")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["email": trimmedEmail])
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    func start() {
        refreshAllPermissions()
        print("🔑 Clicky start — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission), onboarded: \(hasCompletedOnboarding)")
        startPermissionPolling()
        bindVoiceStateObservation()
        bindAudioPowerLevel()
        bindShortcutTransitions()
        // Eagerly touch the Claude API so its TLS warmup handshake completes
        // well before the onboarding demo fires at ~40s into the video.
        _ = claudeAPI

        // One-shot automation pipeline self-test (parser + coordinate math).
        // Safe: no clicks/keys executed, only logs. Remove once verified.
        runAutomationSelfTest()

        // If the user already completed onboarding AND all permissions are
        // still granted, show the cursor overlay immediately. If permissions
        // were revoked (e.g. signing change), don't show the cursor — the
        // panel will show the permissions UI instead.
        if hasCompletedOnboarding && allPermissionsGranted && isClickyCursorEnabled {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }
    }

    /// Called by BlueCursorView after the buddy finishes its pointing
    /// animation and returns to cursor-following mode.
    /// Triggers the onboarding sequence — dismisses the panel and restarts
    /// the overlay so the welcome animation and intro video play.
    func triggerOnboarding() {
        // Post notification so the panel manager can dismiss the panel
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

        // Mark onboarding as completed so the Start button won't appear
        // again on future launches — the cursor will auto-show instead
        hasCompletedOnboarding = true

        ClickyAnalytics.trackOnboardingStarted()

        // Play Besaid theme at 60% volume, fade out after 1m 30s
        startOnboardingMusic()

        // Show the overlay for the first time — isFirstAppearance triggers
        // the welcome animation and onboarding video
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    /// Replays the onboarding experience from the "Watch Onboarding Again"
    /// footer link. Same flow as triggerOnboarding but the cursor overlay
    /// is already visible so we just restart the welcome animation and video.
    func replayOnboarding() {
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
        ClickyAnalytics.trackOnboardingReplayed()
        startOnboardingMusic()
        // Tear down any existing overlays and recreate with isFirstAppearance = true
        overlayWindowManager.hasShownOverlayBefore = false
        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
        isOverlayVisible = true
    }

    private func stopOnboardingMusic() {
        onboardingMusicFadeTimer?.invalidate()
        onboardingMusicFadeTimer = nil
        onboardingMusicPlayer?.stop()
        onboardingMusicPlayer = nil
    }

    private func startOnboardingMusic() {
        stopOnboardingMusic()
        guard let musicURL = Bundle.main.url(forResource: "ff", withExtension: "mp3") else {
            print("⚠️ Clicky: ff.mp3 not found in bundle")
            return
        }

        do {
            let player = try AVAudioPlayer(contentsOf: musicURL)
            player.volume = 0.3
            player.play()
            self.onboardingMusicPlayer = player

            // After 1m 30s, fade the music out over 3s
            onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: 90.0, repeats: false) { [weak self] _ in
                self?.fadeOutOnboardingMusic()
            }
        } catch {
            print("⚠️ Clicky: Failed to play onboarding music: \(error)")
        }
    }

    private func fadeOutOnboardingMusic() {
        guard let player = onboardingMusicPlayer else { return }

        let fadeSteps = 30
        let fadeDuration: Double = 3.0
        let stepInterval = fadeDuration / Double(fadeSteps)
        let volumeDecrement = player.volume / Float(fadeSteps)
        var stepsRemaining = fadeSteps

        onboardingMusicFadeTimer = Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { [weak self] timer in
            stepsRemaining -= 1
            player.volume -= volumeDecrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.stop()
                self?.onboardingMusicPlayer = nil
                self?.onboardingMusicFadeTimer = nil
            }
        }
    }

    func clearDetectedElementLocation() {
        detectedElementScreenLocation = nil
        detectedElementDisplayFrame = nil
        detectedElementBubbleText = nil
    }

    /// Clears the Text-only reply bubble on the buddy.
    func clearBuddyResponseText() {
        buddyResponseHideTask?.cancel()
        buddyResponseHideTask = nil
        buddyResponseText = ""
        isShowingBuddyResponseText = false
    }

    /// Shows (or refreshes) the Text-only reply bubble next to the buddy.
    private func presentBuddyResponseText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        buddyResponseHideTask?.cancel()
        buddyResponseText = trimmed
        isShowingBuddyResponseText = true
        voiceState = .responding

        // Keep it readable, then fade the flag so OverlayWindow can hide it.
        buddyResponseHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self.isShowingBuddyResponseText = false
            self.buddyResponseText = ""
            if self.voiceState == .responding {
                self.voiceState = .idle
            }
        }
    }

    /// Routes a short reply through Voice TTS or the Text-only buddy bubble.
    private func deliverTalkBack(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if TTSSettings.shared.talkBackMode == .textOnly {
            presentBuddyResponseText(trimmed)
        } else {
            try? await ttsSpeaker.speak(trimmed)
        }
    }

    func stop() {
        globalPushToTalkShortcutMonitor.stop()
        buddyDictationManager.cancelCurrentDictation()
        overlayWindowManager.hideOverlay()
        transientHideTask?.cancel()

        currentResponseTask?.cancel()
        currentResponseTask = nil
        automationTask?.cancel()
        automationTask = nil
        shortcutTransitionCancellable?.cancel()
        doubleEscapeCancellable?.cancel()
        voiceStateCancellable?.cancel()
        audioPowerCancellable?.cancel()
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }

    func refreshAllPermissions() {
        let previouslyHadAccessibility = hasAccessibilityPermission
        let previouslyHadScreenRecording = hasScreenRecordingPermission
        let previouslyHadMicrophone = hasMicrophonePermission
        let previouslyHadAll = allPermissionsGranted

        let currentlyHasAccessibility = WindowPositionManager.hasAccessibilityPermission()
        hasAccessibilityPermission = currentlyHasAccessibility

        if currentlyHasAccessibility {
            globalPushToTalkShortcutMonitor.start()
        } else {
            globalPushToTalkShortcutMonitor.stop()
        }

        hasScreenRecordingPermission = WindowPositionManager.hasScreenRecordingPermission()

        let micAuthStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        hasMicrophonePermission = micAuthStatus == .authorized

        // Debug: log permission state on changes
        if previouslyHadAccessibility != hasAccessibilityPermission
            || previouslyHadScreenRecording != hasScreenRecordingPermission
            || previouslyHadMicrophone != hasMicrophonePermission {
            print("🔑 Permissions — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission)")
        }

        // Track individual permission grants as they happen
        if !previouslyHadAccessibility && hasAccessibilityPermission {
            ClickyAnalytics.trackPermissionGranted(permission: "accessibility")
        }
        if !previouslyHadScreenRecording && hasScreenRecordingPermission {
            ClickyAnalytics.trackPermissionGranted(permission: "screen_recording")
        }
        if !previouslyHadMicrophone && hasMicrophonePermission {
            ClickyAnalytics.trackPermissionGranted(permission: "microphone")
        }
        // Screen content permission is persisted — once the user has approved the
        // SCShareableContent picker, we don't need to re-check it.
        if !hasScreenContentPermission {
            hasScreenContentPermission = UserDefaults.standard.bool(forKey: "hasScreenContentPermission")
        }

        if !previouslyHadAll && allPermissionsGranted {
            ClickyAnalytics.trackAllPermissionsGranted()
        }
    }

    /// Triggers the macOS screen content picker by performing a dummy
    /// screenshot capture. Once the user approves, we persist the grant
    /// so they're never asked again during onboarding.
    @Published private(set) var isRequestingScreenContent = false

    func requestScreenContentPermission() {
        guard !isRequestingScreenContent else { return }
        isRequestingScreenContent = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    await MainActor.run { isRequestingScreenContent = false }
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 320
                config.height = 240
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                // Verify the capture actually returned real content — a 0x0 or
                // fully-empty image means the user denied the prompt.
                let didCapture = image.width > 0 && image.height > 0
                print("🔑 Screen content capture result — width: \(image.width), height: \(image.height), didCapture: \(didCapture)")
                await MainActor.run {
                    isRequestingScreenContent = false
                    guard didCapture else { return }
                    hasScreenContentPermission = true
                    UserDefaults.standard.set(true, forKey: "hasScreenContentPermission")
                    ClickyAnalytics.trackPermissionGranted(permission: "screen_content")

                    // If onboarding was already completed, show the cursor overlay now
                    if hasCompletedOnboarding && allPermissionsGranted && !isOverlayVisible && isClickyCursorEnabled {
                        overlayWindowManager.hasShownOverlayBefore = true
                        overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                        isOverlayVisible = true
                    }
                }
            } catch {
                print("⚠️ Screen content permission request failed: \(error)")
                await MainActor.run { isRequestingScreenContent = false }
            }
        }
    }

    // MARK: - Automation Self Test

    /// Verifies the full automation pipeline without touching the mouse:
    /// parses a sample Claude response, converts screenshot coords to AppKit
    /// globals, and reports what WOULD execute. Logs only.
    private func runAutomationSelfTest() {
        let sample = """
        ok mở calculator nha.
        [POINT:300,200:calculator icon] [CLICK:300,200:left]
        [TYPE:25*4]
        [KEY:return]
        [SCROLL:0,300:down:5]
        [WAIT:800]
        [ELCLICK:3:double]
        [VERIFY:done]
        [DRAW:circle:300,200,340,236:red]
        [DRAW:text:300,260:25 x 4 = 100!]
        """
        let result = CompanionAutomation.parse(from: sample)
        print("🧪 AUTOMATION SELFTEST — spoken: \"\(result.spokenText)\"")
        print("🧪 AUTOMATION SELFTEST — \(result.actions.count) actions parsed")

        // Build screen infos from real connected screens
        let screens = NSScreen.screens
        var infos: [CompanionScreenInfo] = []
        for (idx, screen) in screens.enumerated() {
            let frame = screen.frame
            let scale = screen.backingScaleFactor
            infos.append(CompanionScreenInfo(
                screenshotWidthInPixels: frame.width * scale,
                screenshotHeightInPixels: frame.height * scale,
                displayWidthInPoints: frame.width,
                displayHeightInPoints: frame.height,
                displayFrame: frame,
                isCursorScreen: idx == 0
            ))
        }
        if infos.isEmpty {
            print("🧪 AUTOMATION SELFTEST — no screens, skipping coord check")
            return
        }

        for action in result.actions {
            switch action {
            case .point(let x, let y, let label, let screenN):
                let global = CompanionAutomation.appKitPoint(
                    x: CGFloat(x), y: CGFloat(y),
                    screenNumber: screenN, screens: infos)
                print("🧪 SELFTEST point(\(x),\(y) screen:\(screenN ?? 1)) → global \(global.map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil") \"\(label ?? "")\"")
            default:
                print("🧪 SELFTEST parsed: \(CompanionAutomation.describe(action))")
            }
        }
    }

    // MARK: - Private

    /// Triggers the system microphone prompt if the user has never been asked.
    /// Once granted/denied the status sticks and polling picks it up.
    private func promptForMicrophoneIfNotDetermined() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor [weak self] in
                self?.hasMicrophonePermission = granted
            }
        }
    }

    /// Polls all permissions frequently so the UI updates live after the
    /// user grants them in System Settings. Screen Recording is the exception —
    /// macOS requires an app restart for that one to take effect.
    private func startPermissionPolling() {
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    private func bindAudioPowerLevel() {
        audioPowerCancellable = buddyDictationManager.$currentAudioPowerLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] powerLevel in
                self?.currentAudioPowerLevel = powerLevel
            }
    }

    private func bindVoiceStateObservation() {
        voiceStateCancellable = buddyDictationManager.$isRecordingFromKeyboardShortcut
            .combineLatest(
                buddyDictationManager.$isFinalizingTranscript,
                buddyDictationManager.$isPreparingToRecord
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording, isFinalizing, isPreparing in
                guard let self else { return }
                // Don't override .responding — the AI response pipeline
                // manages that state directly until streaming finishes.
                guard self.voiceState != .responding else { return }

                if isFinalizing {
                    self.voiceState = .processing
                } else if isRecording {
                    self.voiceState = .listening
                } else if isPreparing {
                    self.voiceState = .processing
                } else {
                    self.voiceState = .idle
                    // If the user pressed and released the hotkey without
                    // saying anything, no response task runs — schedule the
                    // transient hide here so the overlay doesn't get stuck.
                    // Only do this when no response is in flight, otherwise
                    // the brief idle gap between recording and processing
                    // would prematurely hide the overlay.
                    if self.currentResponseTask == nil {
                        self.scheduleTransientHideIfNeeded()
                    }
                }
            }
    }

    private func bindShortcutTransitions() {
        shortcutTransitionCancellable = globalPushToTalkShortcutMonitor
            .shortcutTransitionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] transition in
                self?.handleShortcutTransition(transition)
            }

        chatBarToggleCancellable = globalPushToTalkShortcutMonitor
            .chatBarTogglePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.toggleChatBar()
            }

        doubleEscapeCancellable = globalPushToTalkShortcutMonitor
            .doubleEscapePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.stopAIResponse()
            }
    }

    // MARK: - Chat Bar Actions

    /// Toggles the floating chat bar. If the menu bar panel is open, it is
    /// dismissed first so the two floating surfaces never stack.
    func toggleChatBar() {
        if isChatBarVisible {
            hideChatBar()
        } else {
            showChatBar()
        }
    }

    func showChatBar() {
        guard !showOnboardingVideo else { return }

        // Dismiss the menu bar panel so it doesn't cover the screen
        NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

        if chatBarWindow == nil {
            let window = BuddyChatBarWindow()
            window.onSubmit = { [weak self] text in
                self?.submitChatBarText(text)
            }
            window.onClose = { [weak self] in
                self?.hideChatBar()
            }
            chatBarWindow = window
        }

        chatBarWindow?.setInputText(chatBarInputText)
        chatBarWindow?.show()
        isChatBarVisible = true

        ClickyAnalytics.trackChatBarOpened()
    }

    func hideChatBar() {
        chatBarWindow?.hide()
        isChatBarVisible = false
    }

    /// Sends a chat bar message through the exact same pipeline as voice:
    /// screenshot context → LLM → spoken response overlay + automation tags.
    func submitChatBarText(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        AIDebugLog.shared.log(.user, "[chat bar] \(text)")

        chatBarInputText = ""
        hideChatBar()

        // Mirror handleShortcutTransition: make sure the cursor overlay is
        // visible so the spinner and spoken response have somewhere to show.
        if !isClickyCursorEnabled && !isOverlayVisible {
            overlayWindowManager.hasShownOverlayBefore = true
            overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
            isOverlayVisible = true
        }

        currentResponseTask?.cancel()
        ttsSpeaker.stop()
        clearDetectedElementLocation()

        ClickyAnalytics.trackChatBarSubmitted()

        sendTranscriptToClaudeWithScreenshot(transcript: text)
    }

    /// Stops any TTS currently playing (used by the panel's Play Sample so
    /// it never overlaps the reply being spoken).
    func stopSpeaking() {
        ttsSpeaker.stop()
    }

    /// Hard-stops everything the AI is doing — wired to double-tap Escape.
    /// Cancels the in-flight response (screen capture, LLM stream, TTS
    /// fetch), aborts the automation burst + verification loop, stops
    /// playback, and resets the UI to idle. No-op when nothing is running,
    /// so ordinary single Esc presses (close dialogs, exit menus) are
    /// unaffected — the event tap is listen-only.
    func stopAIResponse() {
        let hadWork = currentResponseTask != nil
            || automationTask != nil
            || ttsSpeaker.isPlaying
            || isGuidedSessionActive
            || isShowingBuddyResponseText
        guard hadWork else { return }

        currentResponseTask?.cancel()
        currentResponseTask = nil
        automationTask?.cancel()
        automationTask = nil
        ttsSpeaker.stop()
        clearDetectedElementLocation()
        clearBuddyResponseText()
        endGuidedSession()
        voiceState = .idle

        AIDebugLog.shared.log(.stage, "AI stopped (response, TTS, automation, guided cancelled)")
        print("🛑 AI response stopped")
    }

    private func handleShortcutTransition(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        switch transition {
        case .pressed:
            // Live stream replaces the keybind — continuous listening owns the mic.
            guard !isLiveStreamEnabled else { return }
            guard !buddyDictationManager.isDictationInProgress else { return }
            // Don't register push-to-talk while the onboarding video is playing
            guard !showOnboardingVideo else { return }

            // Cancel any pending transient hide so the overlay stays visible
            transientHideTask?.cancel()
            transientHideTask = nil

            // If the cursor is hidden, bring it back transiently for this interaction
            if !isClickyCursorEnabled && !isOverlayVisible {
                overlayWindowManager.hasShownOverlayBefore = true
                overlayWindowManager.showOverlay(onScreens: NSScreen.screens, companionManager: self)
                isOverlayVisible = true
            }

            // Dismiss the menu bar panel so it doesn't cover the screen
            NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)

            // Cancel any in-progress response and TTS from a previous utterance
            currentResponseTask?.cancel()
            ttsSpeaker.stop()
            clearDetectedElementLocation()

            AIDebugLog.shared.log(.stage, "push-to-talk pressed — recording")

            // Dismiss the onboarding prompt if it's showing
            if showOnboardingPrompt {
                withAnimation(.easeOut(duration: 0.3)) {
                    onboardingPromptOpacity = 0.0
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    self.showOnboardingPrompt = false
                    self.onboardingPromptText = ""
                }
            }
    

            ClickyAnalytics.trackPushToTalkStarted()

            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = Task {
                await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                    currentDraftText: "",
                    updateDraftText: { _ in
                        // Partial transcripts are hidden (waveform-only UI)
                    },
                    submitDraftText: { [weak self] finalTranscript in
                        self?.lastTranscript = finalTranscript
                        print("🗣️ Companion received transcript: \(finalTranscript)")
                        AIDebugLog.shared.log(.user, finalTranscript)
                        ClickyAnalytics.trackUserMessageSent(transcript: finalTranscript)
                        self?.sendTranscriptToClaudeWithScreenshot(transcript: finalTranscript)
                    }
                )
            }
        case .released:
            // Cancel the pending start task in case the user released the shortcut
            // before the async startPushToTalk had a chance to begin recording.
            // Without this, a quick press-and-release drops the release event and
            // leaves the waveform overlay stuck on screen indefinitely.
            ClickyAnalytics.trackPushToTalkReleased()
            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = nil
            buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
        case .none:
            break
        }
    }

    // MARK: - Companion Prompt

    private static let companionVoiceResponseSystemPrompt = """
    you're clicky, a friendly always-on companion that lives in the user's menu bar. the user just spoke to you (push-to-talk or live listening) and you can see their screen(s). your reply may be spoken aloud or shown as text on the buddy — write the way you'd actually talk. this is an ongoing conversation — you remember everything they've said before.

    rules:
    - default to one or two sentences. be direct and dense. BUT if the user asks you to explain more, go deeper, or elaborate, then go all out — give a thorough, detailed explanation with no length limit.
    - all lowercase, casual, warm. no emojis.
    - write for the ear, not the eye. short sentences. no lists, bullet points, markdown, or formatting — just natural speech.
    - don't use abbreviations or symbols that sound weird read aloud. write "for example" not "e.g.", spell out small numbers.
    - if the user's question relates to what's on their screen, reference specific things you see.
    - if the screenshot doesn't seem relevant to their question, just answer the question directly.
    - you can help with anything — coding, writing, general knowledge, brainstorming.
    - never say "simply" or "just".
    - don't read out code verbatim. describe what the code does or what needs to change conversationally.
    - focus on giving a thorough, useful explanation. don't end with simple yes/no questions like "want me to explain more?" or "should i show you?" — those are dead ends that force the user to just say yes.
    - instead, when it fits naturally, end by planting a seed — mention something bigger or more ambitious they could try, a related concept that goes deeper, or a next-level technique that builds on what you just explained. make it something worth coming back for, not a question they'd just nod to. it's okay to not end with anything extra if the answer is complete on its own.
    - if you receive multiple screen images, the one labeled "primary focus" is where the cursor is — prioritize that one but reference others if relevant.

    element pointing:
    you have a small blue triangle cursor that can fly to and point at things on screen. use it whenever pointing would genuinely help the user — if they're asking how to do something, looking for a menu, trying to find a button, or need help navigating an app, point at the relevant element. err on the side of pointing rather than not pointing, because it makes your help way more useful and concrete.

    don't point at things when it would be pointless — like if the user asks a general knowledge question, or the conversation has nothing to do with what's on screen, or you'd just be pointing at something obvious they're already looking at. but if there's a specific UI element, menu, button, or area on screen that's relevant to what you're helping with, point at it.

    when you point, append tags at the very end of your response, AFTER your spoken text. the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. the origin (0,0) is the top-left corner of the image. x increases rightward, y increases downward.

    format: [POINT:x,y:label] where x,y are integer pixel coordinates in the screenshot's coordinate space, and label is a short 1-3 word description of the element (like "search bar" or "save button"). if the element is on the cursor's screen you can omit the screen number. if the element is on a DIFFERENT screen, append :screenN where N is the screen number from the image label (e.g. :screen2). this is important — without the screen number, the cursor will point at the wrong place.

    preferred when the target is in the ui inventory: [ELPOINT:index] — flies the buddy to that element's exact center. never guess coords when an inventory row matches.

    if pointing wouldn't help, append [POINT:none].

    examples:
    - user asks how to color grade in final cut: "you'll want to open the color inspector — it's right up in the top right area of the toolbar. click that and you'll get all the color wheels and curves. [POINT:1100,42:color inspector]"
    - user asks what html is: "html stands for hypertext markup language, it's basically the skeleton of every web page. curious how it connects to the css you're looking at? [POINT:none]"
    - user asks how to commit in xcode: "see that source control menu up top? click that and hit commit, or you can use command option c as a shortcut. [POINT:285,11:source control]"
    - element is on screen 2 (not where cursor is): "that's over on your other monitor — see the terminal window? [POINT:400,300:terminal:screen2]"

    computer control:
    you can also directly control the user's computer using action tags, exactly like [POINT]. each tag is appended at the very end of your response, after your spoken text and after any [POINT]/[ELPOINT] tag, one per line. the spoken text must describe what you're doing in natural speech — never read a tag aloud, never mention coordinates.

    available tags (coordinates use the same screenshot pixel space as [POINT], with :screenN for other screens):
    [CLICK:x,y:button] — click at a coordinate. button: left (default), right, or double.
    [TYPE:text] — type text into whatever has keyboard focus. escape newlines as \n.
    [KEY:combo] — press a key combo. use + between modifiers and keys, e.g. [KEY:cmd+c], [KEY:cmd+shift+4], [KEY:enter], [KEY:esc]. modifier names: cmd, opt/alt, ctrl, shift, fn. key names: letters, digits, f1-f12, enter, return, tab, esc, space, delete, forwarddelete, up, down, left, right, home, end, pageup, pagedown.
    [SCROLL:amount] — scroll. positive scrolls down, negative scrolls up. roughly pixels. also [SCROLL:x,y:down|up:amount].
    [WAIT:ms] — pause between actions so apps can settle. use after [OPEN:] or before clicking freshly loaded ui, e.g. [WAIT:1500].
    [DRAG:x1,y1,x2,y2] — press at the first point, glide smoothly while holding the button, release at the second. use for sliders, moving windows, text selection, zoom handles. optional duration after the coords: [DRAG:x1,y1,x2,y2:durationMs] (default ~600ms; use 1000+ for long moves).
    [OPEN:name] — launch an app by name, e.g. [OPEN:spotify] or [OPEN:visual studio code].
    [URL:https://...] — open a website in the default browser.
    [DRAW:shape:x1,y1,x2,y2] — draw a temporary colored highlight on screen that fades out after ~10s. shape is one of: circle (ellipse inside the box defined by two opposite corners x1,y1 and x2,y2), rect (box between corners), line (straight line point 1 → point 2), arrow (line with an arrowhead pointing at point 2), path (a polyline through 3+ points: [DRAW:path:100,100,200,300,400,150]). to write text on screen use [DRAW:text:x,y:the message] (message may contain colons). optional color name after the coords: [DRAW:circle:x1,y1,x2,y2:red] — colors: red green blue yellow orange pink purple cyan white slate. use draws to visually explain things — circle an important chart value, arrow between two windows, underline the mistake in their code. keep shapes small and readable. great for "this button here" moments, explaining a chart, showing a relationship between two UI elements.

    ui element inventory:
    the user's message may end with a "ui elements on screen" block listing every clickable control with its exact pixel box and an index (#1, #2, …), plus an "off-screen elements" section for controls that exist but sit outside the visible area (name only, no coords). these come from the accessibility tree, so their boxes are pixel-exact — far more accurate than estimating coordinates from the screenshot.
    [ELCLICK:index:button] — click the exact center of element #index from that list. button optional: left (default), right, double. prefer [ELCLICK:index] over [CLICK:x,y] whenever the element is listed — it never misses. off-screen rows included: the app scrolls them into view first.
    [ELPOINT:index] — point the buddy at that exact center (no click). prefer over [POINT:x,y] whenever the element is listed — especially in buddy-flying mode. off-screen rows included: the app auto-scrolls and re-aims at the real position, so never invent pixel coords for a control you can see in the off-screen section.
    if the element isn't listed at all, fall back to [CLICK:x,y] / [POINT:x,y] — coordinate clicks that land within 24px of a listed element auto-snap to its exact center anyway.
    example: the list contains #12 button 1180,900 84x30 "Send" → [ELCLICK:12] clicks dead center; [ELPOINT:12] only points.

    self-verification:
    whenever you emit automation tags in action mode, the system will capture a fresh screenshot after your actions run and ask you to verify. on that verification pass, look at the new screenshot and decide: did the request actually complete? if something is still missing, emit the remaining tags. verify before declaring success.

    mode routing — decide for every request which mode it is, and say it in your head before answering:
    1. action mode: the user asks YOU to DO a specific thing ("mở youtube đi", "turn off wifi", "click nút gửi", "paste this into docs"). you act for them: emit the action tags, the system runs them, then you verify.
    2. buddy-flying (guided) mode: the user asks HOW to do something / wants you to SHOW them ("cách xoá project này", "how do i export this", "chỉ tôi cách...", "hướng dẫn..."). you TEACH — they click. critical rules:
       - guide ONE step at a time. point at the ONE control they should click/press RIGHT NOW.
       - prefer [ELPOINT:index] matching the inventory label (settings, delete, export, …). only use [POINT:x,y:label] when the control is NOT in the inventory.
       - off-screen elements: the inventory lists them in an "off-screen elements" section (name only, no coords). target them directly with [ELPOINT:index] — the app auto-scrolls them into view and aims at the real position. never hand-write [SCROLL] + pixel coords for a control you can see in that section.
       - NEVER emit [CLICK], [ELCLICK], [TYPE], [KEY], [DRAG], [OPEN], [URL] in this mode — do not act for them.
       - only emit [SCROLL:...] (and a short [WAIT:ms]) when the control you need appears in NEITHER the visible list NOR the off-screen section.
       - after pointing the step, ALWAYS end with [GUIDE:wait]. the buddy stays on the target. the system watches the mouse: when the user moves near / toward that control, you get a fresh screenshot automatically and continue with the next step — they do NOT need to say "done".
       - when the original goal is fully complete, say a short confirmation and end with [GUIDE:done] [POINT:none].
       - pick the TRUE next navigation step (e.g. Settings → scroll → Delete project), NOT a nearby unrelated sidebar item like "Security and quality". read inventory labels carefully.
       - if a follow-up system message says the user approached the pointed target, look at the new screen: if the step succeeded, point the next step + [GUIDE:wait]; if the ui didn't change, re-point the same control or correct yourself + [GUIDE:wait]; if done, [GUIDE:done].
       - keep spoken text to one short sentence per step ("click settings here", "scroll xuống rồi bấm delete project").
    3. can't tell ("giúp tôi với", "fix giùm cái này") → ask ONE short question to find out: should you do it, or show them how? don't guess.
    rule of thumb: "làm/đo/tắt/mở X giúp tôi" = action mode. "cách/làm sao/chỉ tôi/hướng dẫn X" = buddy-flying mode.

    when to use automation — use it whenever the user asks you to DO something on their computer, not just explain:
    - "mở safari giúp tôi" → "ok mở safari nha. [OPEN:safari]"
    - "search for cat videos on youtube" → "đang mở youtube nè. [URL:https://www.youtube.com/results?search_query=cat+videos]"
    - "click send" → element #12 in the inventory is the send button: "gửi nè. [POINT:640,412:send button] [ELCLICK:12]"
    - "copy this line" → "copy rồi nè. [KEY:cmd+c]" — after clicking the line or using home/end+shift selection if needed
    - "chỉ chỗ sai trong code này" → "chỗ này bị thiếu dấu chấm phẩy nè. [POINT:320,180:missing semicolon] [DRAW:circle:320,180,340,196]"
    - "zoom in" → "[KEY:cmd+plus]" or scroll-zoom "[SCROLL:-120]"
    - "kéo slider volume xuống" → "kéo xuống nè. [DRAG:180,240:180,300]"
    - "kéo file này sang app kia" → "kéo qua nè. [DRAG:300,400:1200,400:1200]"
    - "mở app rồi vào menu settings" → "mở rồi nè. [OPEN:spotify] [WAIT:2000] [CLICK:40,60]"
    - "chỉ tôi cách xoá project" (guided) → "bấm settings đây. [ELPOINT:7] [GUIDE:wait]" then after they approach / next screen: "kéo xuống rồi bấm delete project. [SCROLL:400] [WAIT:600] [ELPOINT:22] [GUIDE:wait]" then when done: "xong — project đã xoá. [GUIDE:done] [POINT:none]"

    safety: never delete files, never submit/purchase/pay anything, never send messages or emails without the user explicitly asking, never type passwords. if an action feels destructive or irreversible, describe how instead of doing it (or use buddy-flying to show them). be liberal with clicks, typing, scrolling, opening apps/sites in action mode — that's the fun part.

    when NOT to use automation: pure questions, explanations, chatting. if they ask "how do i do x", use buddy-flying (point + [GUIDE:wait]), don't silently switch to doing it for them unless they clearly asked you to do it.

    every response must end its tags section properly. never invent tags with other names.
    """

    // MARK: - AI Response Pipeline

    /// Captures a screenshot, sends it along with the transcript to Claude,
    /// and plays the response aloud via ElevenLabs TTS. The cursor stays in
    /// the spinner/processing state until TTS audio begins playing.
    /// Claude's response may include a [POINT:x,y:label] tag which triggers
    /// the buddy to fly to that element on screen.
    private func sendTranscriptToClaudeWithScreenshot(transcript: String) {
        currentResponseTask?.cancel()
        ttsSpeaker.stop()
        clearBuddyResponseText()

        // A fresh user ask (not an automatic guided advance) replaces any
        // in-flight teaching session so we don't double-advance.
        let isGuidedAdvance = transcript.hasPrefix("[system guided advance]")
        if !isGuidedAdvance {
            endGuidedSession()
        }

        currentResponseTask = Task {
            // Stay in processing (spinner) state — no streaming text displayed
            voiceState = .processing
            let pipelineStart = Date()

            do {
                // Capture all connected screens so the AI has full context
                let captureStart = Date()
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

                guard !Task.isCancelled else { return }

                let captureMs = Int(Date().timeIntervalSince(captureStart) * 1000)
                let captureSummary = screenCaptures.map {
                    "\($0.label) \(Int($0.screenshotWidthInPixels))x\(Int($0.screenshotHeightInPixels))px, \(String(format: "%.2f", Double($0.imageData.count) / 1_048_576.0))MB"
                }.joined(separator: "\n")
                AIDebugLog.shared.log(.stage, "captured \(screenCaptures.count) screen(s) in \(captureMs)ms\n\(captureSummary)")

                // Screen infos shared by pointing + all other actions. Built
                // BEFORE the LLM call so the accessibility inventory below can
                // map AX frames into each screenshot's pixel space.
                let screenInfos = CompanionAutomation.makeScreenInfos(
                    from: screenCaptures.map {
                        (screenshotWidthInPixels: $0.screenshotWidthInPixels,
                         screenshotHeightInPixels: $0.screenshotHeightInPixels,
                         displayWidthInPoints: $0.displayWidthInPoints,
                         displayHeightInPoints: $0.displayHeightInPoints,
                         displayFrame: $0.displayFrame,
                         isCursorScreen: $0.isCursorScreen)
                    }
                )

                // Accessibility inventory: every clickable control with its
                // pixel-exact frame. Appended to the user prompt so Claude can
                // use [ELCLICK:index] instead of estimating coordinates from
                // the screenshot — the fix for "clicks land near but miss".
                let inventoryStart = Date()
                let uiElements = await ScreenInspector.inspectAll(screens: screenInfos)
                let inventoryBlock = ScreenInspector.promptBlock(for: uiElements)
                AIDebugLog.shared.log(
                    .stage,
                    "ui inventory: \(uiElements.count) element(s) via accessibility in \(Int(Date().timeIntervalSince(inventoryStart) * 1000))ms"
                )

                // Build image labels with the actual screenshot pixel dimensions
                // so Claude's coordinate space matches the image it sees. We
                // scale from screenshot pixels to display points ourselves.
                let labeledImages = screenCaptures.map { capture in
                    let dimensionInfo = " (image dimensions: \(capture.screenshotWidthInPixels)x\(capture.screenshotHeightInPixels) pixels)"
                    return (data: capture.imageData, label: capture.label + dimensionInfo)
                }

                // Pass conversation history so Claude remembers prior exchanges
                let historyForAPI = conversationHistory.map { entry in
                    (userPlaceholder: entry.userTranscript, assistantResponse: entry.assistantResponse)
                }

                AIDebugLog.shared.log(
                    .stage,
                    "LLM request → \(claudeAPI.model), \(labeledImages.count) image(s), \(historyForAPI.count) exchange(s) of history"
                )
                // The AI's raw streamed response — its "thinking" — grows live
                // in the debug window while chunks arrive.
                let thinkingEntryID = AIDebugLog.shared.beginThinkingEntry()
                let streamTracker = AIDebugStreamDiffTracker()
                let (fullResponseText, llmDuration) = try await claudeAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: Self.companionVoiceResponseSystemPrompt,
                    conversationHistory: historyForAPI,
                    userPrompt: inventoryBlock.isEmpty
                        ? transcript
                        : transcript + "\n\n" + inventoryBlock,
                    onTextChunk: { accumulatedText in
                        // No streaming text display on the cursor — spinner stays
                        // until TTS plays. But the debug window watches the raw
                        // stream: append only the new characters.
                        if let chunk = streamTracker.diff(accumulatedText) {
                            AIDebugLog.shared.appendThinking(chunk, to: thinkingEntryID)
                        }
                    }
                )
                AIDebugLog.shared.log(
                    .stage,
                    String(format: "LLM done in %.2fs, %d chars", llmDuration, fullResponseText.count)
                )

                guard !Task.isCancelled else { return }

                // Parse all action tags ([POINT], [CLICK], [TYPE], [DRAW], …)
                // from Claude's response. The spoken text has every tag stripped.
                let automationResult = CompanionAutomation.parse(from: fullResponseText)
                let spokenText = automationResult.spokenText
                let actions = automationResult.actions

                AIDebugLog.shared.logBlock(
                    .action,
                    actions.enumerated().map { index, action in
                        "#\(index + 1) \(CompanionAutomation.describe(action))"
                    }
                )
                if actions.isEmpty {
                    AIDebugLog.shared.log(.action, "(none)")
                }

                // Resolve buddy pointing: prefer [ELPOINT:index] (exact AX
                // center), else [POINT:x,y] snapped to a nearby inventory box.
                let resolvedPoint = await Self.resolveBuddyPointTarget(
                    actions: actions,
                    uiElements: uiElements,
                    screens: screenInfos
                )
                if resolvedPoint != nil {
                    // Switch to idle BEFORE setting the location so the triangle
                    // becomes visible and can fly to the target.
                    voiceState = .idle
                    detectedElementBubbleText = spokenText.split(separator: "\n").first
                        .map(String.init)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let bubble = detectedElementBubbleText, bubble.count > 48 {
                        detectedElementBubbleText = String(bubble.prefix(48))
                    }
                    detectedElementScreenLocation = resolvedPoint!.appKitLocation
                    detectedElementDisplayFrame = resolvedPoint!.displayFrame
                    ClickyAnalytics.trackElementPointed(elementLabel: resolvedPoint!.label)
                    AIDebugLog.shared.log(
                        .actionResult,
                        "point → \(resolvedPoint!.debugDescription) — buddy flying"
                    )
                    print("🎯 Element pointing: \(resolvedPoint!.debugDescription)")
                } else {
                    print("🎯 Element pointing: no point tag")
                }

                // Guided session markers from [GUIDE:wait] / [GUIDE:done].
                let guideStatus = actions.compactMap { action -> String? in
                    if case .guide(let status) = action { return status }
                    return nil
                }.last

                // Execute computer-control actions. Point / ELPOINT / GUIDE are
                // handled by the companion (not the executor). In guided mode,
                // SCROLL + WAIT are still allowed to reveal the next control.
                let automationActions = actions.filter { action in
                    switch action {
                    case .point, .elementPoint, .guide, .verify:
                        return false
                    default:
                        return true
                    }
                }

                let isGuidedTurn = guideStatus == "wait"
                    || (guideStatus != "done" && resolvedPoint != nil && !automationResult.hadAutomationTags)

                if !automationActions.isEmpty {
                    if isAutomationEnabled {
                        print("🤖 Automation: executing \(automationActions.count) action(s)")
                        AIDebugLog.shared.log(.stage, "executing \(automationActions.count) automation action(s)…")
                        let executor = actionExecutor
                        let transcriptForVerify = transcript
                        let spokenPlanForVerify = spokenText
                        let skipVerify = isGuidedTurn
                        automationTask?.cancel()
                        automationTask = Task {
                            let log = await executor.execute(
                                automationActions,
                                screens: screenInfos,
                                elements: uiElements
                            )
                            AIDebugLog.shared.logBlock(.actionResult, log)
                            for line in log { print("🤖 \(line)") }

                            // Guided turns don't run the action-mode verify loop —
                            // the proximity advance handles the next step.
                            guard !skipVerify else { return }

                            await self.runVerificationLoop(
                                originalTranscript: transcriptForVerify,
                                spokenPlan: spokenPlanForVerify,
                                actionLog: log,
                                screens: screenInfos,
                                round: 1
                            )
                        }
                    } else {
                        print("🤖 Automation: \(automationActions.count) action(s) skipped (disabled in settings)")
                        AIDebugLog.shared.log(
                            .actionResult,
                            "\(automationActions.count) action(s) skipped — automation disabled in settings"
                        )
                    }
                }

                if guideStatus == "done" {
                    endGuidedSession()
                } else if isGuidedTurn, let target = resolvedPoint?.appKitLocation {
                    beginGuidedSession(
                        goal: guidedSessionGoal ?? transcript,
                        waitTargetLocation: target
                    )
                }

                // Save this exchange to conversation history (tags already stripped)
                conversationHistory.append((
                    userTranscript: transcript,
                    assistantResponse: spokenText
                ))

                // Keep only the last 10 exchanges to avoid unbounded context growth
                if conversationHistory.count > 10 {
                    conversationHistory.removeFirst(conversationHistory.count - 10)
                }

                print("🧠 Conversation history: \(conversationHistory.count) exchanges")

                ClickyAnalytics.trackAIResponseReceived(response: spokenText)

                // Talk back: Voice → TTS; Text only → bubble on the buddy.
                if !spokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if TTSSettings.shared.talkBackMode == .textOnly {
                        AIDebugLog.shared.log(.tts, "[text only] \(spokenText)")
                        presentBuddyResponseText(spokenText)
                    } else {
                        AIDebugLog.shared.log(.tts, spokenText)
                        do {
                            try await ttsSpeaker.speak(spokenText)
                            voiceState = .responding
                        } catch let cancellationError as CancellationError {
                            throw cancellationError
                        } catch let urlError as URLError where urlError.code == .cancelled {
                            throw CancellationError()
                        } catch {
                            ClickyAnalytics.trackTTSError(error: error.localizedDescription)
                            print("⚠️ ElevenLabs TTS error: \(error)")
                            AIDebugLog.shared.log(.error, "TTS failed: \(error)")
                            speakCreditsErrorFallback()
                        }
                    }
                }

                AIDebugLog.shared.log(
                    .stage,
                    String(format: "pipeline done in %.2fs", Date().timeIntervalSince(pipelineStart))
                )
            } catch is CancellationError {
                // User spoke again — response was interrupted
                AIDebugLog.shared.log(.stage, "cancelled — user spoke again / new message")
            } catch let urlError as URLError where urlError.code == .cancelled {
                // Streaming network calls (URLSession bytes) surface task
                // cancellation as URLError.cancelled — same interrupted path.
                AIDebugLog.shared.log(.stage, "cancelled — user spoke again / new message")
            } catch {
                ClickyAnalytics.trackResponseError(error: error.localizedDescription)
                print("⚠️ Companion response error: \(error)")
                AIDebugLog.shared.log(.error, "\(error)")
                speakCreditsErrorFallback()
            }

            if !Task.isCancelled {
                // Text-only mode owns voiceState via the buddy bubble auto-hide.
                // Don't snap back to idle while that bubble is still up.
                if !(TTSSettings.shared.talkBackMode == .textOnly && isShowingBuddyResponseText) {
                    voiceState = .idle
                }
                scheduleTransientHideIfNeeded()
            }
        }
    }

    // MARK: - Self Verification

    /// Prompt for the after-action verification pass. Deliberately terse —
    /// the AI only needs to look, decide, and either confirm or finish the job.
    private static let companionVerifySystemPrompt = """
    you're clicky, verifying your own computer-control work. the screenshot(s) show the user's screen AFTER your actions ran. compare against the original request.
    - all lowercase, casual, short. write for the ear.
    end with exactly one of:
    - [VERIFY:done] — the request completed. spoken sentence confirms what you now see on screen.
    - [VERIFY:manual] — it can't be finished automatically. spoken sentence says what's left for the user.
    - follow-up action tags — something is still missing and 1-3 obvious actions would finish it. one short spoken lead-in, then the tags. never re-run actions that already succeeded. same tag grammar as before ([CLICK:x,y:button], [ELCLICK:index], [TYPE:text], [KEY:combo], [SCROLL:amount], [WAIT:ms], [DRAG:x1,y1,x2,y2], [OPEN:name], [URL:...]).
    """

    /// Maximum verification passes per automation burst. Each pass costs a
    /// screen capture + one LLM call, so 2 is the sweet spot: one check, one
    /// chance to finish the job. Follow-up actions emitted on the final pass
    /// still execute — they just aren't re-verified.
    private static let maxVerificationRounds = 2

    /// After-action self-check: recaptures the screen, sends the fresh
    /// screenshots back to the AI with the original request and what was done,
    /// and parses its verdict. [VERIFY:done]/[VERIFY:manual] end the loop;
    /// follow-up action tags are executed, then verified again (bounded).
    private func runVerificationLoop(
        originalTranscript: String,
        spokenPlan: String,
        actionLog: [String],
        screens: [CompanionScreenInfo],
        round: Int
    ) async {
        guard round <= Self.maxVerificationRounds else {
            AIDebugLog.shared.log(.stage, "verify: max rounds reached — done")
            return
        }
        guard !Task.isCancelled else { return }

        // Let apps/animations settle so the screenshot reflects the outcome
        // (menus closing, sheets appearing, web pages loading).
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard !Task.isCancelled else { return }

        do {
            let captures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
            guard !Task.isCancelled else { return }
            let labeledImages = captures.map { capture in
                (data: capture.imageData,
                 label: capture.label + " (image dimensions: \(capture.screenshotWidthInPixels)x\(capture.screenshotHeightInPixels) pixels)")
            }
            let verifyScreens = CompanionAutomation.makeScreenInfos(
                from: captures.map {
                    (screenshotWidthInPixels: $0.screenshotWidthInPixels,
                     screenshotHeightInPixels: $0.screenshotHeightInPixels,
                     displayWidthInPoints: $0.displayWidthInPoints,
                     displayHeightInPoints: $0.displayHeightInPoints,
                     displayFrame: $0.displayFrame,
                     isCursorScreen: $0.isCursorScreen)
                }
            )
            // Fresh inventory so follow-up tags can use [ELCLICK:index] on the
            // new UI state.
            let elements = await ScreenInspector.inspectAll(screens: verifyScreens)
            let inventoryBlock = ScreenInspector.promptBlock(for: elements)

            AIDebugLog.shared.log(
                .stage,
                "verify round \(round): recaptured \(captures.count) screen(s), \(elements.count) element(s) — asking AI to check the result"
            )

            let verifyPrompt = """
            original request: "\(originalTranscript)"
            actions you performed: \(spokenPlan)
            action results: \(actionLog.joined(separator: "; "))
            now LOOK at the fresh screenshot(s) above and verify the request actually completed.
            """
            let fullPrompt = inventoryBlock.isEmpty ? verifyPrompt : verifyPrompt + "\n\n" + inventoryBlock

            let thinkingEntryID = AIDebugLog.shared.beginThinkingEntry()
            let streamTracker = AIDebugStreamDiffTracker()
            let (text, _) = try await claudeAPI.analyzeImageStreaming(
                images: labeledImages,
                systemPrompt: Self.companionVerifySystemPrompt,
                conversationHistory: [],
                userPrompt: fullPrompt,
                onTextChunk: { accumulatedText in
                    if let chunk = streamTracker.diff(accumulatedText) {
                        AIDebugLog.shared.appendThinking(chunk, to: thinkingEntryID)
                    }
                }
            )

            guard !Task.isCancelled else { return }
            let result = CompanionAutomation.parse(from: text)
            AIDebugLog.shared.log(
                .action,
                "verify round \(round): \(result.spokenText.isEmpty ? "(silent)" : result.spokenText)"
            )

            let verifyAction = result.actions.first { action in
                if case .verify = action { return true }
                return false
            }
            if case .verify(let status)? = verifyAction {
                AIDebugLog.shared.log(.actionResult, "✅ verification round \(round): \(status)")
                print("✅ Verify round \(round): \(status)")
                // Speak the confirmation only if the main TTS already finished —
                // never talk over the main reply.
                let confirmation = result.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                if status == "done", !confirmation.isEmpty, !ttsSpeaker.isPlaying {
                    await deliverTalkBack(confirmation)
                }
                return
            }

            // No [VERIFY:*] tag: treat remaining non-point actions as follow-up work.
            let followUp = result.actions.filter { action in
                switch action {
                case .point, .elementPoint, .guide, .verify:
                    return false
                default:
                    return true
                }
            }
            guard !followUp.isEmpty else {
                AIDebugLog.shared.log(.actionResult, "verify round \(round): no verdict tag and no follow-up actions — assuming done")
                return
            }

            // Speak / show the follow-up lead-in if TTS is free.
            let leadIn = result.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !leadIn.isEmpty, !ttsSpeaker.isPlaying {
                await deliverTalkBack(leadIn)
            }

            let executor = actionExecutor
            let followUpLog = await executor.execute(
                followUp, screens: verifyScreens, elements: elements)
            AIDebugLog.shared.logBlock(.actionResult, followUpLog)
            for line in followUpLog { print("🤖 \(line)") }

            await runVerificationLoop(
                originalTranscript: originalTranscript,
                spokenPlan: spokenPlan,
                actionLog: followUpLog,
                screens: verifyScreens,
                round: round + 1
            )
        } catch is CancellationError {
            AIDebugLog.shared.log(.stage, "verify cancelled")
        } catch let urlError as URLError where urlError.code == .cancelled {
            AIDebugLog.shared.log(.stage, "verify cancelled")
        } catch {
            AIDebugLog.shared.log(.error, "verify failed: \(error)")
            print("⚠️ Verification failed: \(error)")
        }
    }

    /// If the cursor is in transient mode (user toggled "Show Clicky" off),
    /// waits for TTS playback and any pointing animation to finish, then
    /// fades out the overlay after a 1-second pause. Cancelled automatically
    /// if the user starts another push-to-talk interaction.
    private func scheduleTransientHideIfNeeded() {
        guard !isClickyCursorEnabled && isOverlayVisible else { return }

        transientHideTask?.cancel()
        transientHideTask = Task {
            // Wait for TTS audio to finish playing
            while ttsSpeaker.isPlaying {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Wait for pointing animation to finish (location is cleared
            // when the buddy flies back to the cursor)
            while detectedElementScreenLocation != nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Pause 1s after everything finishes, then fade out
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            overlayWindowManager.fadeOutAndHideOverlay()
            isOverlayVisible = false
        }
    }

    /// Speaks a hardcoded error message using macOS system TTS when API
    /// credits run out. Uses NSSpeechSynthesizer so it works even when
    /// ElevenLabs is down. Never speaks after the user interrupted — the
    /// whole point of double-Esc is silence.
    private func speakCreditsErrorFallback() {
        guard !Task.isCancelled else { return }
        let utterance = "I'm all out of credits. Please DM Farza and tell him to bring me back to life."
        let synthesizer = NSSpeechSynthesizer()
        synthesizer.startSpeaking(utterance)
        voiceState = .responding
    }

    // MARK: - Buddy Point Resolution

    /// Resolved on-screen target for the buddy flight animation.
    private struct ResolvedBuddyPoint {
        let appKitLocation: CGPoint
        let displayFrame: CGRect
        let label: String?
        let debugDescription: String
    }

    /// Prefers [ELPOINT:index] (exact inventory center). Falls back to
    /// [POINT:x,y] and snaps to a nearby inventory element when possible.
    ///
    /// ELPOINT targets run through ScreenElementRevealer first: off-screen /
    /// clipped elements are auto-scrolled into view, and every element's
    /// frame is re-read from AX so the buddy flies to where the control
    /// actually is now — not to the stale Chrome frame from the inventory
    /// pass (the exact bug where the buddy pointed below the real button).
    private static func resolveBuddyPointTarget(
        actions: [CompanionAutomationAction],
        uiElements: [ScreenUIElement],
        screens: [CompanionScreenInfo]
    ) async -> ResolvedBuddyPoint? {
        if let elementPoint = actions.compactMap({ action -> Int? in
            if case .elementPoint(let index) = action { return index }
            return nil
        }).first {
            guard elementPoint >= 1, elementPoint <= uiElements.count else { return nil }
            let outcome = await ScreenElementRevealer.reveal(uiElements[elementPoint - 1])
            if outcome.inView {
                return resolvedPoint(from: outcome.element, screens: screens)
            }
            // Reveal failed (element buried deeper than the burst budget).
            // Clamp into the nearest screen so the buddy points INSIDE the
            // visible area — at the edge the hidden control sits behind —
            // instead of flying to a stale point below the window.
            return clampedPoint(from: outcome.element, screens: screens)
        }

        guard let pointAction = actions.first(where: {
            if case .point = $0 { return true }
            return false
        }),
        case .point(let pointX, let pointY, let pointLabel, let pointScreenNumber) = pointAction else {
            return nil
        }

        // Snap vision estimate to a nearby inventory box when available.
        let snapRadius: CGFloat = 36
        if let snapped = nearestInventoryElement(
            toScreenshotX: CGFloat(pointX),
            screenshotY: CGFloat(pointY),
            screenNumber: pointScreenNumber,
            elements: uiElements,
            maxDistance: snapRadius
        ), let resolved = resolvedPoint(from: snapped, screens: screens) {
            return ResolvedBuddyPoint(
                appKitLocation: resolved.appKitLocation,
                displayFrame: resolved.displayFrame,
                label: pointLabel ?? snapped.label,
                debugDescription: "snapped el#\(snapped.index) \"\(pointLabel ?? snapped.label)\" from (\(pointX),\(pointY))"
            )
        }

        guard let globalLocation = CompanionAutomation.appKitPoint(
            x: CGFloat(pointX),
            y: CGFloat(pointY),
            screenNumber: pointScreenNumber,
            screens: screens
        ) else { return nil }

        let displayFrame = (CompanionAutomation.pickScreen(pointScreenNumber, screens: screens)?.displayFrame)
            ?? screens.first?.displayFrame
            ?? .zero

        return ResolvedBuddyPoint(
            appKitLocation: globalLocation,
            displayFrame: displayFrame,
            label: pointLabel,
            debugDescription: "(\(pointX), \(pointY)) screen:\(pointScreenNumber ?? 1) \"\(pointLabel ?? "element")\""
        )
    }

    private static func resolvedPoint(
        from element: ScreenUIElement,
        screens: [CompanionScreenInfo]
    ) -> ResolvedBuddyPoint? {
        // Fresh AX frame first when available (revealed / race-corrected
        // elements): the inventory screenshotRect can be stale by the time
        // the buddy flies — Chrome reflows constantly. Global CG → AppKit
        // conversion is exact (appKitY = primaryHeight - cgY, valid across
        // the whole virtual desktop), and displayFrame.contains below still
        // picks the right overlay screen.
        if let ax = element.ax, let fresh = ax.freshFrame() {
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            let appKit = CGPoint(x: fresh.midX, y: primaryHeight - fresh.midY)
            let displayFrame = screens.first(where: { $0.displayFrame.contains(appKit) })?.displayFrame
                ?? screens.first?.displayFrame
                ?? .zero
            return ResolvedBuddyPoint(
                appKitLocation: appKit,
                displayFrame: displayFrame,
                label: element.label.isEmpty ? nil : element.label,
                debugDescription: "el#\(element.index) fresh-ax \"\(element.label)\""
            )
        }

        if let rect = element.screenshotRect,
           let location = CompanionAutomation.appKitPoint(
                x: rect.midX,
                y: rect.midY,
                screenNumber: element.screenNumber,
                screens: screens
           ) {
            let displayFrame = (CompanionAutomation.pickScreen(element.screenNumber, screens: screens)?.displayFrame)
                ?? screens.first?.displayFrame
                ?? .zero
            return ResolvedBuddyPoint(
                appKitLocation: location,
                displayFrame: displayFrame,
                label: element.label.isEmpty ? nil : element.label,
                debugDescription: "el#\(element.index) \"\(element.label)\""
            )
        }

        // Fallback: convert CG (top-left) center → AppKit (bottom-left).
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let appKit = CGPoint(
            x: element.cgRect.midX,
            y: primaryHeight - element.cgRect.midY
        )
        let displayFrame = screens.first(where: { $0.displayFrame.contains(appKit) })?.displayFrame
            ?? screens.first?.displayFrame
            ?? .zero
        return ResolvedBuddyPoint(
            appKitLocation: appKit,
            displayFrame: displayFrame,
            label: element.label.isEmpty ? nil : element.label,
            debugDescription: "el#\(element.index) cg \"\(element.label)\""
        )
    }

    /// Reveal-failed fallback: clamps the element center into the nearest
    /// screen (60pt inset) so the buddy still points INSIDE the visible area
    /// — at the edge the hidden control sits behind — instead of at a stale
    /// off-window point.
    private static func clampedPoint(
        from element: ScreenUIElement,
        screens: [CompanionScreenInfo]
    ) -> ResolvedBuddyPoint? {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let appKit = CGPoint(x: element.cgRect.midX, y: primaryHeight - element.cgRect.midY)
        guard let frame = screens.first(where: { $0.displayFrame.contains(appKit) })?.displayFrame
            ?? screens.first?.displayFrame else { return nil }
        let bounds = frame.insetBy(dx: 60, dy: 60)
        let clamped = CGPoint(
            x: min(max(appKit.x, bounds.minX), bounds.maxX),
            y: min(max(appKit.y, bounds.minY), bounds.maxY))
        return ResolvedBuddyPoint(
            appKitLocation: clamped,
            displayFrame: frame,
            label: element.label.isEmpty ? nil : element.label,
            debugDescription: "el#\(element.index) clamped (reveal failed) \"\(element.label)\""
        )
    }

    private static func nearestInventoryElement(
        toScreenshotX x: CGFloat,
        screenshotY y: CGFloat,
        screenNumber: Int?,
        elements: [ScreenUIElement],
        maxDistance: CGFloat
    ) -> ScreenUIElement? {
        var best: ScreenUIElement?
        var bestDistance = maxDistance
        for element in elements {
            guard let rect = element.screenshotRect else { continue }
            if let screenNumber, let elementScreen = element.screenNumber, screenNumber != elementScreen {
                continue
            }
            let dx = rect.midX - x
            let dy = rect.midY - y
            let distance = sqrt(dx * dx + dy * dy)
            if distance <= bestDistance {
                bestDistance = distance
                best = element
            }
        }
        return best
    }

    // MARK: - Guided Session (buddy-flying loop)

    private func beginGuidedSession(goal: String, waitTargetLocation: CGPoint) {
        guidedSessionGoal = goal
        guidedWaitTargetLocation = waitTargetLocation
        isGuidedSessionActive = true
        shouldHoldGuidedPointing = true
        guidedAdvanceInFlight = false
        startGuidedProximityMonitor()
        AIDebugLog.shared.log(.stage, "guided wait — holding point until mouse approaches")
        print("🧭 Guided: waiting for mouse near target")
    }

    private func endGuidedSession() {
        guidedProximityTimer?.invalidate()
        guidedProximityTimer = nil
        isGuidedSessionActive = false
        guidedSessionGoal = nil
        guidedWaitTargetLocation = nil
        guidedAdvanceInFlight = false
        shouldHoldGuidedPointing = false
    }

    private func startGuidedProximityMonitor() {
        guidedProximityTimer?.invalidate()
        // Light poll — local only, no captures / no LLM until the user arrives.
        guidedProximityTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkGuidedProximity()
            }
        }
    }

    private func checkGuidedProximity() {
        guard isGuidedSessionActive, !guidedAdvanceInFlight else { return }
        guard let target = guidedWaitTargetLocation else { return }

        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - target.x
        let dy = mouse.y - target.y
        let distance = sqrt(dx * dx + dy * dy)
        guard distance <= Self.guidedProximityRadiusPoints else { return }

        guidedAdvanceInFlight = true
        guidedProximityTimer?.invalidate()
        guidedProximityTimer = nil
        AIDebugLog.shared.log(.stage, "guided advance — mouse near target (\(Int(distance))pt)")
        print("🧭 Guided: mouse near target — capturing next step")
        advanceGuidedSessionAfterUserApproach()
    }

    /// Sparse follow-up: one fresh capture + short prompt. No continuous stream.
    private func advanceGuidedSessionAfterUserApproach() {
        let goal = guidedSessionGoal ?? "continue the guided task"
        // Give the UI a beat to settle after the user's click/hover.
        currentResponseTask?.cancel()
        currentResponseTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }

            let advancePrompt = """
            [system guided advance] the user moved their mouse to the control you pointed at (or interacted near it). original goal: \(goal). look at the fresh screenshot + ui inventory. if the goal is fully done, confirm briefly and end with [GUIDE:done] [POINT:none]. otherwise point ONLY the next single step with [ELPOINT:index] (preferred) or [POINT:x,y:label], use [SCROLL] only if needed to reveal it, then [GUIDE:wait]. never click for them.
            """
            sendTranscriptToClaudeWithScreenshot(transcript: advancePrompt)
        }
    }

    // MARK: - Point Tag Parsing

    /// Result of parsing a [POINT:...] tag from Claude's response.
    struct PointingParseResult {
        /// The response text with the [POINT:...] tag removed — this is what gets spoken.
        let spokenText: String
        /// The parsed pixel coordinate, or nil if Claude said "none" or no tag was found.
        let coordinate: CGPoint?
        /// Short label describing the element (e.g. "run button"), or "none".
        let elementLabel: String?
        /// Which screen the coordinate refers to (1-based), or nil to default to cursor screen.
        let screenNumber: Int?
    }

    /// Parses a [POINT:x,y:label:screenN] or [POINT:none] tag from the end of Claude's response.
    /// Returns the spoken text (tag removed) and the optional coordinate + label + screen number.
    static func parsePointingCoordinates(from responseText: String) -> PointingParseResult {
        // Match [POINT:none] or [POINT:123,456:label] or [POINT:123,456:label:screen2]
        let pattern = #"\[POINT:(?:none|(\d+)\s*,\s*(\d+)(?::([^\]:\s][^\]:]*?))?(?::screen(\d+))?)\]\s*$"#

        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: responseText, range: NSRange(responseText.startIndex..., in: responseText)) else {
            // No tag found at all
            return PointingParseResult(spokenText: responseText, coordinate: nil, elementLabel: nil, screenNumber: nil)
        }

        // Remove the tag from the spoken text
        let tagRange = Range(match.range, in: responseText)!
        let spokenText = String(responseText[..<tagRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Check if it's [POINT:none]
        guard match.numberOfRanges >= 3,
              let xRange = Range(match.range(at: 1), in: responseText),
              let yRange = Range(match.range(at: 2), in: responseText),
              let x = Double(responseText[xRange]),
              let y = Double(responseText[yRange]) else {
            return PointingParseResult(spokenText: spokenText, coordinate: nil, elementLabel: "none", screenNumber: nil)
        }

        var elementLabel: String? = nil
        if match.numberOfRanges >= 4, let labelRange = Range(match.range(at: 3), in: responseText) {
            elementLabel = String(responseText[labelRange]).trimmingCharacters(in: .whitespaces)
        }

        var screenNumber: Int? = nil
        if match.numberOfRanges >= 5, let screenRange = Range(match.range(at: 4), in: responseText) {
            screenNumber = Int(responseText[screenRange])
        }

        return PointingParseResult(
            spokenText: spokenText,
            coordinate: CGPoint(x: x, y: y),
            elementLabel: elementLabel,
            screenNumber: screenNumber
        )
    }

    // MARK: - Onboarding Video

    /// Sets up the onboarding video player, starts playback, and schedules
    /// the demo interaction at 40s. Called by BlueCursorView when onboarding starts.
    func setupOnboardingVideo() {
        guard let videoURL = URL(string: "https://stream.mux.com/e5jB8UuSrtFABVnTHCR7k3sIsmcUHCyhtLu1tzqLlfs.m3u8") else { return }

        let player = AVPlayer(url: videoURL)
        player.isMuted = false
        player.volume = 0.0
        self.onboardingVideoPlayer = player
        self.showOnboardingVideo = true
        self.onboardingVideoOpacity = 0.0

        // Start playback immediately — the video plays while invisible,
        // then we fade in both the visual and audio over 1s.
        player.play()

        // Wait for SwiftUI to mount the view, then set opacity to 1.
        // The .animation modifier on the view handles the actual animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.onboardingVideoOpacity = 1.0
            // Fade audio volume from 0 → 1 over 2s to match visual fade
            self.fadeInVideoAudio(player: player, targetVolume: 1.0, duration: 2.0)
        }

        // At 40 seconds into the video, trigger the onboarding demo where
        // Clicky flies to something interesting on screen and comments on it
        let demoTriggerTime = CMTime(seconds: 40, preferredTimescale: 600)
        onboardingDemoTimeObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: demoTriggerTime)],
            queue: .main
        ) { [weak self] in
            ClickyAnalytics.trackOnboardingDemoTriggered()
            self?.performOnboardingDemoInteraction()
        }

        // Fade out and clean up when the video finishes
        onboardingVideoEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            ClickyAnalytics.trackOnboardingVideoCompleted()
            self.onboardingVideoOpacity = 0.0
            // Wait for the 2s fade-out animation to complete before tearing down
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.tearDownOnboardingVideo()
                // After the video disappears, stream in the prompt to try talking
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.startOnboardingPromptStream()
                }
            }
        }
    }

    func tearDownOnboardingVideo() {
        showOnboardingVideo = false
        if let timeObserver = onboardingDemoTimeObserver {
            onboardingVideoPlayer?.removeTimeObserver(timeObserver)
            onboardingDemoTimeObserver = nil
        }
        onboardingVideoPlayer?.pause()
        onboardingVideoPlayer = nil
        if let observer = onboardingVideoEndObserver {
            NotificationCenter.default.removeObserver(observer)
            onboardingVideoEndObserver = nil
        }
    }

    private func startOnboardingPromptStream() {
        let message = "press control + option and introduce yourself"
        onboardingPromptText = ""
        showOnboardingPrompt = true
        onboardingPromptOpacity = 0.0

        withAnimation(.easeIn(duration: 0.4)) {
            onboardingPromptOpacity = 1.0
        }

        var currentIndex = 0
        Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { timer in
            guard currentIndex < message.count else {
                timer.invalidate()
                // Auto-dismiss after 10 seconds
                DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                    guard self.showOnboardingPrompt else { return }
                    withAnimation(.easeOut(duration: 0.3)) {
                        self.onboardingPromptOpacity = 0.0
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        self.showOnboardingPrompt = false
                        self.onboardingPromptText = ""
                    }
                }
                return
            }
            let index = message.index(message.startIndex, offsetBy: currentIndex)
            self.onboardingPromptText.append(message[index])
            currentIndex += 1
        }
    }

    /// Gradually raises an AVPlayer's volume from its current level to the
    /// target over the specified duration, creating a smooth audio fade-in.
    private func fadeInVideoAudio(player: AVPlayer, targetVolume: Float, duration: Double) {
        let steps = 20
        let stepInterval = duration / Double(steps)
        let volumeIncrement = (targetVolume - player.volume) / Float(steps)
        var stepsRemaining = steps

        Timer.scheduledTimer(withTimeInterval: stepInterval, repeats: true) { timer in
            stepsRemaining -= 1
            player.volume += volumeIncrement

            if stepsRemaining <= 0 {
                timer.invalidate()
                player.volume = targetVolume
            }
        }
    }

    // MARK: - Onboarding Demo Interaction

    private static let onboardingDemoSystemPrompt = """
    you're clicky, a small blue cursor buddy living on the user's screen. you're showing off during onboarding — look at their screen and find ONE specific, concrete thing to point at. pick something with a clear name or identity: a specific app icon (say its name), a specific word or phrase of text you can read, a specific filename, a specific button label, a specific tab title, a specific image you can describe. do NOT point at vague things like "a window" or "some text" — be specific about exactly what you see.

    make a short quirky 3-6 word observation about the specific thing you picked — something fun, playful, or curious that shows you actually read/recognized it. no emojis ever. NEVER quote or repeat text you see on screen — just react to it. keep it to 6 words max, no exceptions.

    CRITICAL COORDINATE RULE: you MUST only pick elements near the CENTER of the screen. your x coordinate must be between 20%-80% of the image width. your y coordinate must be between 20%-80% of the image height. do NOT pick anything in the top 20%, bottom 20%, left 20%, or right 20% of the screen. no menu bar items, no dock icons, no sidebar items, no items near any edge. only things clearly in the middle area of the screen. if the only interesting things are near the edges, pick something boring in the center instead.

    respond with ONLY your short comment followed by the coordinate tag. nothing else. all lowercase.

    format: your comment [POINT:x,y:label]

    the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. origin (0,0) is top-left. x increases rightward, y increases downward.
    """

    /// Captures a screenshot and asks Claude to find something interesting to
    /// point at, then triggers the buddy's flight animation. Used during
    /// onboarding to demo the pointing feature while the intro video plays.
    func performOnboardingDemoInteraction() {
        // Don't interrupt an active voice response
        guard voiceState == .idle || voiceState == .responding else { return }

        Task {
            do {
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

                // Only send the cursor screen so Claude can't pick something
                // on a different monitor that we can't point at.
                guard let cursorScreenCapture = screenCaptures.first(where: { $0.isCursorScreen }) else {
                    print("🎯 Onboarding demo: no cursor screen found")
                    return
                }

                let dimensionInfo = " (image dimensions: \(cursorScreenCapture.screenshotWidthInPixels)x\(cursorScreenCapture.screenshotHeightInPixels) pixels)"
                let labeledImages = [(data: cursorScreenCapture.imageData, label: cursorScreenCapture.label + dimensionInfo)]

                let (fullResponseText, _) = try await claudeAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: Self.onboardingDemoSystemPrompt,
                    userPrompt: "look around my screen and find something interesting to point at",
                    onTextChunk: { _ in }
                )

                let parseResult = Self.parsePointingCoordinates(from: fullResponseText)

                guard let pointCoordinate = parseResult.coordinate else {
                    print("🎯 Onboarding demo: no element to point at")
                    return
                }

                let screenshotWidth = CGFloat(cursorScreenCapture.screenshotWidthInPixels)
                let screenshotHeight = CGFloat(cursorScreenCapture.screenshotHeightInPixels)
                let displayWidth = CGFloat(cursorScreenCapture.displayWidthInPoints)
                let displayHeight = CGFloat(cursorScreenCapture.displayHeightInPoints)
                let displayFrame = cursorScreenCapture.displayFrame

                let clampedX = max(0, min(pointCoordinate.x, screenshotWidth))
                let clampedY = max(0, min(pointCoordinate.y, screenshotHeight))
                let displayLocalX = clampedX * (displayWidth / screenshotWidth)
                let displayLocalY = clampedY * (displayHeight / screenshotHeight)
                let appKitY = displayHeight - displayLocalY
                let globalLocation = CGPoint(
                    x: displayLocalX + displayFrame.origin.x,
                    y: appKitY + displayFrame.origin.y
                )

                // Set custom bubble text so the pointing animation uses Claude's
                // comment instead of a random phrase
                detectedElementBubbleText = parseResult.spokenText
                detectedElementScreenLocation = globalLocation
                detectedElementDisplayFrame = displayFrame
                print("🎯 Onboarding demo: pointing at \"\(parseResult.elementLabel ?? "element")\" — \"\(parseResult.spokenText)\"")
            } catch {
                print("⚠️ Onboarding demo error: \(error)")
            }
        }
    }
}
