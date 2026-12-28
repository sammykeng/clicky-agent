//
//  CompanionPanelView.swift
//  leanring-buddy
//
//  The SwiftUI content hosted inside the menu bar panel. Shows the companion
//  voice status, push-to-talk shortcut, and quick settings. Designed to feel
//  like Loom's recording panel — dark, rounded, minimal, and special.
//

import AVFoundation
import SwiftUI

struct CompanionPanelView: View {
    @ObservedObject var companionManager: CompanionManager
    /// Panel re-renders when provider settings change (activeKind, baseURL,
    /// stored keys) so rows like the API-key field appear/disappear live.
    @ObservedObject var providerSettings: AIProviderSettings = .shared
    @State private var emailInput: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader
            Divider()
                .background(DS.Colors.borderSubtle)
                .padding(.horizontal, 16)

            permissionsCopySection
                .padding(.top, 16)
                .padding(.horizontal, 16)

            if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 12)

                modelPickerRow
                    .padding(.horizontal, 16)

                aiProviderSection
                    .padding(.horizontal, 16)

                shortcutsSection
                    .padding(.horizontal, 16)

                voiceSection
                    .padding(.horizontal, 16)

                automationToggleRow
                    .padding(.horizontal, 16)

                liveStreamToggleRow
                    .padding(.horizontal, 16)

                debugWindowRow
                    .padding(.horizontal, 16)
            }

            if !companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 16)

                settingsSection
                    .padding(.horizontal, 16)
            }

            if !companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 16)

                startButton
                    .padding(.horizontal, 16)
            }

            // Show Clicky toggle — hidden for now
            // if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
            //     Spacer()
            //         .frame(height: 16)
            //
            //     showClickyCursorToggleRow
            //         .padding(.horizontal, 16)
            // }

            if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                Spacer()
                    .frame(height: 16)

                dmFarzaButton
                    .padding(.horizontal, 16)
            }

            Spacer(minLength: 12)

            Divider()
                .background(DS.Colors.borderSubtle)
                .padding(.horizontal, 16)

            footerSection
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .frame(width: 320)
        .background(panelBackground)
    }

    // MARK: - Header

    private var panelHeader: some View {
        HStack {
            HStack(spacing: 8) {
                // Animated status dot
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                    .shadow(color: statusDotColor.opacity(0.6), radius: 4)

                Text("Clicky")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(DS.Colors.textPrimary)
            }

            Spacer()

            Text(statusText)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)

            Button(action: {
                NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            .pointerCursor()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - Permissions Copy

    @ViewBuilder
    private var permissionsCopySection: some View {
        if companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
            Text(companionManager.isLiveStreamEnabled
                 ? "Listening live — just talk, no keybind needed."
                 : "Hold Control+Option to talk.")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.allPermissionsGranted && !companionManager.hasSubmittedEmail {
            VStack(alignment: .leading, spacing: 4) {
                Text("Drop your email to get started.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
                Text("If I keep building this, I'll keep you in the loop.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.allPermissionsGranted {
            Text("You're all set. Hit Start to meet Clicky.")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.hasCompletedOnboarding {
            // Permissions were revoked after onboarding — tell user to re-grant
            VStack(alignment: .leading, spacing: 6) {
                Text("Permissions needed")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(DS.Colors.textSecondary)

                Text("Some permissions were revoked. Grant all four below to keep using Clicky.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Hi, I'm Farza. This is Clicky.")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(DS.Colors.textSecondary)

                Text("A side project I made for fun to help me learn stuff as I use my computer.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Nothing runs in the background. Clicky will only take a screenshot when you press the hot key. So, you can give that permission in peace. If you are still sus, eh, I can't do much there champ.")
                    .font(.system(size: 11))
                    .foregroundColor(Color(red: 0.9, green: 0.4, blue: 0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Email + Start Button

    @ViewBuilder
    private var startButton: some View {
        if !companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
            if !companionManager.hasSubmittedEmail {
                VStack(spacing: 8) {
                    TextField("Enter your email", text: $emailInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundColor(DS.Colors.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                                .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                        )

                    Button(action: {
                        companionManager.submitEmail(emailInput)
                    }) {
                        Text("Submit")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(DS.Colors.textOnAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                                    .fill(emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                          ? DS.Colors.accent.opacity(0.4)
                                          : DS.Colors.accent)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                    .disabled(emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Button(action: {
                    companionManager.triggerOnboarding()
                }) {
                    Text("Start")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
    }

    // MARK: - Permissions

    private var settingsSection: some View {
        VStack(spacing: 2) {
            Text("PERMISSIONS")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(DS.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)

            microphonePermissionRow

            accessibilityPermissionRow

            screenRecordingPermissionRow

            if companionManager.hasScreenRecordingPermission {
                screenContentPermissionRow
            }

        }
    }

    private var accessibilityPermissionRow: some View {
        let isGranted = companionManager.hasAccessibilityPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Accessibility")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                HStack(spacing: 6) {
                    Button(action: {
                        // Triggers the system accessibility prompt (AXIsProcessTrustedWithOptions)
                        // on first attempt, then opens System Settings on subsequent attempts.
                        WindowPositionManager.requestAccessibilityPermission()
                    }) {
                        Text("Grant")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(DS.Colors.textOnAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(DS.Colors.accent)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()

                    Button(action: {
                        // Reveals the app in Finder so the user can drag it into
                        // the Accessibility list if it doesn't appear automatically
                        // (common with unsigned dev builds).
                        WindowPositionManager.revealAppInFinder()
                        WindowPositionManager.openAccessibilitySettings()
                    }) {
                        Text("Find App")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(DS.Colors.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var screenRecordingPermissionRow: some View {
        let isGranted = companionManager.hasScreenRecordingPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.dashed.badge.record")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Screen Recording")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)

                    Text(isGranted
                         ? "Only takes a screenshot when you use the hotkey"
                         : "Quit and reopen after granting")
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                }
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    // Triggers the native macOS screen recording prompt on first
                    // attempt (auto-adds app to the list), then opens System Settings
                    // on subsequent attempts.
                    WindowPositionManager.requestScreenRecordingPermission()
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private var screenContentPermissionRow: some View {
        let isGranted = companionManager.hasScreenContentPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "eye")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Screen Content")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    companionManager.requestScreenContentPermission()
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private var microphonePermissionRow: some View {
        let isGranted = companionManager.hasMicrophonePermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "mic")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Microphone")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    // Triggers the native macOS microphone permission dialog on
                    // first attempt. If already denied, opens System Settings.
                    let status = AVCaptureDevice.authorizationStatus(for: .audio)
                    if status == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in }
                    } else {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private func permissionRow(
        label: String,
        iconName: String,
        isGranted: Bool,
        settingsURL: String
    ) -> some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    if let url = URL(string: settingsURL) {
                        NSWorkspace.shared.open(url)
                    }
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }



    // MARK: - Automation Toggle

    /// Master switch for computer control (mouse, keyboard, launching apps,
    /// screen drawing). When off, Clicky still answers and points but never
    /// touches the computer.
    private var automationToggleRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "computermouse")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Automation")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { companionManager.isAutomationEnabled },
                set: { companionManager.setAutomationEnabled($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(DS.Colors.accent)
            .scaleEffect(0.8)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Live Stream Toggle

    /// Always-on listening: no keybind needed. The mic hears you, each
    /// utterance is cut on a pause, and the screen is shared with the AI
    /// on every turn (same screenshot pipeline as push-to-talk).
    private var liveStreamToggleRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: companionManager.isLiveStreamEnabled ? "dot.radiowaves.left.and.right" : "dot.radiowaves.up.forward")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(companionManager.isLiveStreamEnabled ? DS.Colors.accent : DS.Colors.textTertiary)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Live stream")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)

                    Text(companionManager.isLiveStreamEnabled
                         ? "listening — just talk, no keybind"
                         : "off — hold the keybind to talk")
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                }
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { companionManager.isLiveStreamEnabled },
                set: { companionManager.setLiveStreamEnabled($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(DS.Colors.accent)
            .scaleEffect(0.8)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Debug Window

    /// Opens/toggles the AI debug window: live view of what the AI is doing
    /// (user input → screens → LLM stream → actions → results → TTS).
    private var debugWindowRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "ant")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Debug Window")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            panelMiniButton("Show") {
                NotificationCenter.default.post(name: .clickyDismissPanel, object: nil)
                NotificationCenter.default.post(name: .clickyToggleDebugWindow, object: nil)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Show Clicky Cursor Toggle

    private var showClickyCursorToggleRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "cursorarrow")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Show Clicky")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { companionManager.isClickyCursorEnabled },
                set: { companionManager.setClickyCursorEnabled($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .tint(DS.Colors.accent)
            .scaleEffect(0.8)
        }
        .padding(.vertical, 4)
    }

    private var speechToTextProviderRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "mic.badge.waveform")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Speech to Text")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Text(companionManager.buddyDictationManager.transcriptionProviderDisplayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)
        }
        .padding(.vertical, 4)
    }

    // MARK: - AI Provider Settings

    @State private var providerKeyInput: String = ""

    private var aiProviderSection: some View {
        VStack(spacing: 4) {
            Text("AI PROVIDER")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(DS.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 4)

            aiProviderRow

            if AIProviderSettings.shared.activeKind.needsAPIKey {
                apiKeyRow
            }

            // The Clicky proxy, Anthropic and OpenRouter have fixed
            // endpoints; only user-pointed servers expose a changeable address.
            switch AIProviderSettings.shared.activeKind {
            case .openAICompatible, .local:
                baseURLRow
            case .proxy, .anthropic, .openRouter:
                EmptyView()
            }
        }
        .task {
            await AIProviderSettings.shared.autoLoadModelsIfMissing(
                for: AIProviderSettings.shared.activeKind
            )
            // Correct a stale stored model (e.g. pre-dropdown defaults) the
            // moment the panel can know the endpoint's catalog.
            snapSelectedModelToList(AIProviderSettings.shared.activeKind)
        }
    }

    private var aiProviderRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "cpu")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Provider")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Menu {
                ForEach(LLMProviderKind.allCases) { kind in
                    Button(action: {
                        selectProviderKind(kind)
                    }) {
                        if kind == AIProviderSettings.shared.activeKind {
                            Label(kind.displayName, systemImage: "checkmark")
                        } else {
                            Text(kind.displayName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(AIProviderSettings.shared.activeKind.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.textPrimary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(DS.Colors.textTertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .pointerCursor()
        }
        .padding(.vertical, 4)
    }

    private var apiKeyRow: some View {
        VStack(spacing: 2) {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "key")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("API Key")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            SecureField(
                AIProviderSettings.apiKeyStatusText(for: AIProviderSettings.shared.activeKind),
                text: $providerKeyInput,
                onCommit: { commitProviderKey() }
            )
            .textFieldStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(DS.Colors.textPrimary)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: 118, alignment: .trailing)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
            .onSubmit(commitProviderKey)

            panelMiniButton("Paste") {
                if let string = NSPasteboard.general.string(forType: .string) {
                    providerKeyInput = string
                }
            }

            panelMiniButton(
                providerSettings.keyTestStates[AIProviderSettings.shared.activeKind] == .testing
                    ? "Testing…"
                    : "Save & Test"
            ) {
                commitProviderKey()
            }
            .disabled(
                providerSettings.keyTestStates[AIProviderSettings.shared.activeKind] == .testing
            )
            }
            .padding(.vertical, 4)

            apiKeyStatusLine
        }
    }

    /// Helper text / result of the last "Save & Test" under the key field.
    @ViewBuilder
    private var apiKeyStatusLine: some View {
        let kind = AIProviderSettings.shared.activeKind
        let state = providerSettings.keyTestStates[kind] ?? .idle

        HStack(spacing: 5) {
            switch state {
            case .idle:
                Text("Paste the key, then Save & Test. Kept in the login Keychain.")
                    .font(.system(size: 9.5))
                    .foregroundColor(DS.Colors.textTertiary)
            case .testing:
                Text("Testing key…")
                    .font(.system(size: 9.5))
                    .foregroundColor(DS.Colors.textTertiary)
            case .ok(let count):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.green)
                Text("Key works · \(count) model\(count == 1 ? "" : "s") available")
                    .font(.system(size: 9.5))
                    .foregroundColor(.green)
            case .failed(let message):
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.red)
                Text(message)
                    .font(.system(size: 9.5))
                    .foregroundColor(.red)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
        }
    }

    /// Small pill button matching the dropdown chrome.
    private func panelMiniButton(
        _ title: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    private var baseURLRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Endpoint")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            TextField(
                "Base URL",
                text: Binding(
                    get: {
                        AIProviderSettings.shared.baseURL(for: AIProviderSettings.shared.activeKind)
                    },
                    set: { newValue in
                        AIProviderSettings.shared.setBaseURL(
                            newValue,
                            for: AIProviderSettings.shared.activeKind
                        )
                    }
                )
            )
            .textFieldStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(DS.Colors.textPrimary)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: 170, alignment: .trailing)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
        }
        .padding(.vertical, 4)
    }

    private func selectProviderKind(_ kind: LLMProviderKind) {
        AIProviderSettings.shared.setActiveKind(kind)
        companionManager.selectedModel = AIProviderSettings.shared.model(for: kind)
        providerKeyInput = ""
        Task { @MainActor in
            // Show this provider's models as soon as the panel can know them
            // (Local, or a key already saved for this provider).
            await AIProviderSettings.shared.autoLoadModelsIfMissing(for: kind)
            snapSelectedModelToList(kind)
        }
    }

    private func commitProviderKey() {
        let kind = AIProviderSettings.shared.activeKind
        let input = providerKeyInput
        providerKeyInput = ""
        Task { @MainActor in
            // One request validates the key and fills the Model dropdown.
            await AIProviderSettings.shared.saveAndTestKey(input, kind: kind)
            snapSelectedModelToList(kind)
        }
    }

    // MARK: - Shortcuts

    private var shortcutsSection: some View {
        VStack(spacing: 4) {
            Text("SHORTCUTS")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(DS.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 4)

            voiceShortcutRow

            chatBarShortcutRow
        }
    }

    private var voiceShortcutRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "mic")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Voice")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            shortcutMenuLabel(
                items: BuddyPushToTalkShortcut.ShortcutOption.allCases.map { option in
                    (label: option.displayText,
                     isSelected: option == BuddyPushToTalkShortcut.currentShortcutOption,
                     action: {
                         BuddyPushToTalkShortcut.setCurrentShortcutOption(option)
                     })
                }
            )
        }
        .padding(.vertical, 4)
    }

    private var chatBarShortcutRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Chat Bar")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            shortcutMenuLabel(
                items: BuddyChatBarShortcut.allCases.map { option in
                    (label: option.displayText,
                     isSelected: option == BuddyChatBarShortcut.current,
                     action: {
                         BuddyChatBarShortcut.setCurrent(option)
                     })
                }
            )
        }
        .padding(.vertical, 4)
    }

    /// Shared dropdown (Menu) renderer for the shortcut rows. Items are
    /// (label, isSelected, action) triples so both enums can reuse it.
    private func shortcutMenuLabel(
        items: [(label: String, isSelected: Bool, action: () -> Void)]
    ) -> some View {
        let currentLabel = items.first(where: { $0.isSelected })?.label ?? items.first?.label ?? ""
        return Menu {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                Button(action: item.action) {
                    if item.isSelected {
                        Label(item.label, systemImage: "checkmark")
                    } else {
                        Text(item.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(currentLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DS.Colors.textPrimary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .pointerCursor()
    }

    // MARK: - Voice (TTS) Settings

    /// Chooses how the buddy's answers are spoken: ElevenLabs (bundled
    /// proxy, or direct with the user's key + voice ID), an own
    /// OpenAI-compatible speech server (Kokoro etc.), or macOS built-in
    /// voices matched to the Language below. Mirrors AI Provider Settings.
    @ObservedObject var ttsSettings: TTSSettings = .shared

    @State private var ttsVoiceIDInput: String = ""
    @State private var ttsElevenKeyInput: String = ""
    @State private var ttsLocalKeyInput: String = ""
    @State private var ttsElevenVoices: [TTSSettings.VoiceOption]? = nil
    @State private var ttsLocalVoices: [TTSSettings.VoiceOption]? = nil
    @State private var ttsLoadState: TTSVoiceLoadState = .idle

    /// Result of a "Load" press on a voice field (mirrors keyTestStates).
    private enum TTSVoiceLoadState: Equatable {
        case idle
        case loading
        case ok(count: Int)
        case failed(String)
    }

    private var voiceSection: some View {
        VStack(spacing: 4) {
            Text("VOICE")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(DS.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 4)

            talkBackModeRow

            // Voice keeps the existing TTS controls. Text only shows replies
            // on the buddy cursor — leave the engine/input UI untouched for Voice.
            if ttsSettings.talkBackMode == .voice {
                ttsEngineRow

                switch ttsSettings.activeEngine {
                case .elevenLabs:
                    ttsElevenVoiceRow
                    ttsElevenVoicePickerRow
                    ttsElevenKeyRow
                case .localServer:
                    ttsLocalAddressRow
                    ttsLocalModelRow
                    ttsLocalVoiceRow
                    ttsLocalVoicePickerRow
                    ttsLocalKeyRow
                case .automatic:
                    ttsAutomaticHintRow
                }

                ttsLanguageRow
                ttsSpeedRow
                ttsPlaySampleRow
            }
        }
    }

    /// Talk back: Text only (bubble on buddy) | Voice (TTS, same UI as before).
    private var talkBackModeRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: ttsSettings.talkBackMode == .voice ? "speaker.wave.2" : "text.bubble")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Talk back")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Picker("", selection: Binding(
                get: { ttsSettings.talkBackMode },
                set: { ttsSettings.setTalkBackMode($0) }
            )) {
                ForEach(TalkBackMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 168)
        }
        .padding(.vertical, 4)
    }

    private var ttsEngineRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Voice")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            shortcutMenuLabel(
                items: TTSEngineKind.allCases.map { kind in
                    (label: kind.displayName,
                     isSelected: kind == ttsSettings.activeEngine,
                     action: {
                         TTSSettings.shared.setActiveEngine(kind)
                         ttsLoadState = .idle
                     })
                }
            )
        }
        .padding(.vertical, 4)
    }

    private var ttsElevenVoiceRow: some View {
        ttsVoiceFieldRow(
            label: "Voice ID",
            icon: "person.wave.2",
            placeholder: "Paste a voice ID",
            text: Binding(
                get: { ttsSettings.elevenLabsVoiceID },
                set: { TTSSettings.shared.setElevenLabsVoiceID($0) }
            ),
            trailingButton: ttsLoadState == .loading ? "Loading…" : "Load",
            trailingAction: { loadElevenLabsVoices() }
        )
    }

    /// Fetched from the user's ElevenLabs account (GET /v1/voices) — pick
    /// one to fill the Voice ID field above.
    @ViewBuilder
    private var ttsElevenVoicePickerRow: some View {
        if let voices = ttsElevenVoices, !voices.isEmpty {
            ttsVoiceMenuRow(
                label: "Your voices",
                icon: "list.bullet",
                voices: voices,
                selectedID: ttsSettings.elevenLabsVoiceID,
                action: { id in TTSSettings.shared.setElevenLabsVoiceID(id) }
            )
        }
    }

    private var ttsElevenKeyRow: some View {
        VStack(spacing: 2) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "key")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text("API key")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }

                Spacer()

                SecureField(
                    TTSSettings.ttsKeyStatusText(stored: TTSSettings.elevenLabsAPIKey()),
                    text: $ttsElevenKeyInput,
                    onCommit: { commitTTSKey(isElevenLabs: true) }
                )
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textPrimary)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 118, alignment: .trailing)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                )
                .onSubmit { commitTTSKey(isElevenLabs: true) }

                panelMiniButton("Paste") {
                    if let string = NSPasteboard.general.string(forType: .string) {
                        ttsElevenKeyInput = string
                    }
                }

                panelMiniButton("Save") {
                    commitTTSKey(isElevenLabs: true)
                }
            }
            .padding(.vertical, 4)

            ttsElevenKeyStatusLine
        }
    }

    @ViewBuilder
    private var ttsElevenKeyStatusLine: some View {
        let stored = TTSSettings.elevenLabsAPIKey()
        HStack(spacing: 5) {
            if stored.isEmpty {
                Text("No key — Clicky speaks through the bundled proxy.")
                    .font(.system(size: 9.5))
                    .foregroundColor(DS.Colors.textTertiary)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.green)
                Text("Your key saved — direct ElevenLabs calls.")
                    .font(.system(size: 9.5))
                    .foregroundColor(.green)
            }
            Spacer()
        }
    }

    private var ttsLocalAddressRow: some View {
        ttsTextFieldRow(
            label: "Address",
            icon: "link",
            placeholder: "http://127.0.0.1:8880/v1",
            text: Binding(
                get: { ttsSettings.localAddress },
                set: { TTSSettings.shared.setLocalAddress($0) }
            ),
            maxWidth: 170
        )
    }

    private var ttsLocalModelRow: some View {
        ttsTextFieldRow(
            label: "Model",
            icon: "cpu",
            placeholder: "kokoro",
            text: Binding(
                get: { ttsSettings.localModel },
                set: { TTSSettings.shared.setLocalModel($0) }
            ),
            maxWidth: 170
        )
    }

    private var ttsLocalVoiceRow: some View {
        ttsVoiceFieldRow(
            label: "Voice",
            icon: "person.wave.2",
            placeholder: "af_heart",
            text: Binding(
                get: { ttsSettings.localVoice },
                set: { TTSSettings.shared.setLocalVoice($0) }
            ),
            trailingButton: ttsLoadState == .loading ? "Loading…" : "Load",
            trailingAction: { loadLocalVoices() }
        )
    }

    @ViewBuilder
    private var ttsLocalVoicePickerRow: some View {
        if let voices = ttsLocalVoices, !voices.isEmpty {
            ttsVoiceMenuRow(
                label: "Server voices",
                icon: "list.bullet",
                voices: voices,
                selectedID: ttsSettings.localVoice,
                action: { id in TTSSettings.shared.setLocalVoice(id) }
            )
        }
    }

    private var ttsLocalKeyRow: some View {
        VStack(spacing: 2) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "key")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text("API key")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }

                Spacer()

                SecureField(
                    TTSSettings.ttsKeyStatusText(stored: TTSSettings.localAPIKey(), optional: true),
                    text: $ttsLocalKeyInput,
                    onCommit: { commitTTSKey(isElevenLabs: false) }
                )
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textPrimary)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 118, alignment: .trailing)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                )
                .onSubmit { commitTTSKey(isElevenLabs: false) }

                panelMiniButton("Paste") {
                    if let string = NSPasteboard.general.string(forType: .string) {
                        ttsLocalKeyInput = string
                    }
                }

                panelMiniButton("Save") {
                    commitTTSKey(isElevenLabs: false)
                }
            }
            .padding(.vertical, 4)

            HStack(spacing: 5) {
                Text("Optional Bearer token for your own server.")
                    .font(.system(size: 9.5))
                    .foregroundColor(DS.Colors.textTertiary)
                Spacer()
            }
        }
    }

    /// Automatic engine: macOS built-in voices, no config beyond Language.
    private var ttsAutomaticHintRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Mac's built-in voices")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Text("no setup needed")
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.textTertiary)
        }
        .padding(.vertical, 4)
    }

    /// Shared by the Automatic engine (voice selection) and the sample.
    private var ttsLanguageRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Language")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            shortcutMenuLabel(
                items: TTSLanguage.allCases.map { language in
                    (label: language.displayName,
                     isSelected: language == ttsSettings.language,
                     action: {
                         TTSSettings.shared.setLanguage(language)
                         ttsLoadState = .idle
                     })
                }
            )
        }
        .padding(.vertical, 4)
    }

    private var ttsSpeedRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "speedometer")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Speed")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            HStack(spacing: 0) {
                ForEach(TTSSpeed.allCases) { speed in
                    ttsSpeedButton(speed)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
        }
        .padding(.vertical, 4)
    }

    private func ttsSpeedButton(_ speed: TTSSpeed) -> some View {
        let isSelected = ttsSettings.speed == speed
        return Button(action: {
            TTSSettings.shared.setSpeed(speed)
        }) {
            Text(speed.displayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isSelected ? DS.Colors.textPrimary : DS.Colors.textTertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? Color.white.opacity(0.1) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    /// Speaks one line through the current engine so the user can hear the
    /// voice (and the language) before chatting.
    private var ttsPlaySampleRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "play.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Hear the voice")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            panelMiniButton("Play Sample") {
                playVoiceSample()
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Voice Section Helpers

    /// Text row with label + trailing field (Address/Model etc.).
    private func ttsTextFieldRow(
        label: String,
        icon: String,
        placeholder: String,
        text: Binding<String>,
        maxWidth: CGFloat
    ) -> some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textPrimary)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: maxWidth, alignment: .trailing)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                )
        }
        .padding(.vertical, 4)
    }

    /// Voice ID row with an extra Load button after the field.
    private func ttsVoiceFieldRow(
        label: String,
        icon: String,
        placeholder: String,
        text: Binding<String>,
        trailingButton: String,
        trailingAction: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 2) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text(label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }

                Spacer()

                TextField(placeholder, text: text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DS.Colors.textPrimary)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 118, alignment: .trailing)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                    )

                panelMiniButton(trailingButton, action: trailingAction)
            }
            .padding(.vertical, 4)

            ttsLoadStatusLine
        }
    }

    /// Fetched-voices dropdown row.
    private func ttsVoiceMenuRow(
        label: String,
        icon: String,
        voices: [TTSSettings.VoiceOption],
        selectedID: String,
        action: @escaping (String) -> Void
    ) -> some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Menu {
                ForEach(voices) { voice in
                    Button(action: { action(voice.id) }) {
                        if voice.id == selectedID {
                            Label(voice.name, systemImage: "checkmark")
                        } else {
                            Text(voice.name)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(voices.first(where: { $0.id == selectedID })?.name ?? "Pick a voice")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(DS.Colors.textTertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                )
                .frame(maxWidth: 140)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .pointerCursor()
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var ttsLoadStatusLine: some View {
        HStack(spacing: 5) {
            switch ttsLoadState {
            case .idle:
                Text("Paste an ID or press Load to list voices.")
                    .font(.system(size: 9.5))
                    .foregroundColor(DS.Colors.textTertiary)
            case .loading:
                Text("Loading voices…")
                    .font(.system(size: 9.5))
                    .foregroundColor(DS.Colors.textTertiary)
            case .ok(let count):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.green)
                Text("\(count) voice\(count == 1 ? "" : "s") found — pick one below.")
                    .font(.system(size: 9.5))
                    .foregroundColor(.green)
            case .failed(let message):
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundColor(.red)
                Text(message)
                    .font(.system(size: 9.5))
                    .foregroundColor(.red)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
        }
    }

    /// Saves a TTS key to the Keychain. For ElevenLabs it also refreshes the
    /// voice list so the dropdown fills right away.
    private func commitTTSKey(isElevenLabs: Bool) {
        let input = isElevenLabs ? ttsElevenKeyInput : ttsLocalKeyInput
        if isElevenLabs {
            TTSSettings.setElevenLabsAPIKey(input)
            ttsElevenKeyInput = ""
        } else {
            TTSSettings.setLocalAPIKey(input)
            ttsLocalKeyInput = ""
        }
        if isElevenLabs && !input.isEmpty {
            loadElevenLabsVoices()
        }
    }

    private func loadElevenLabsVoices() {
        let keyInput = ttsElevenKeyInput
        ttsLoadState = .loading
        Task { @MainActor in
            // A key pasted but not saved yet: use (and keep) it for the fetch.
            if !keyInput.isEmpty {
                TTSSettings.setElevenLabsAPIKey(keyInput)
            }
            do {
                let voices = try await TTSSettings.fetchElevenLabsVoices(apiKey: keyInput.isEmpty ? nil : keyInput)
                ttsElevenVoices = voices
                ttsLoadState = .ok(count: voices.count)
            } catch {
                ttsLoadState = .failed(error.localizedDescription)
            }
        }
    }

    private func loadLocalVoices() {
        let keyInput = ttsLocalKeyInput
        let address = ttsSettings.localAddress
        ttsLoadState = .loading
        Task { @MainActor in
            do {
                let voices = try await TTSSettings.fetchLocalVoices(
                    address: address,
                    apiKey: keyInput.isEmpty ? nil : keyInput
                )
                ttsLocalVoices = voices
                ttsLoadState = .ok(count: voices.count)
            } catch {
                ttsLoadState = .failed(error.localizedDescription)
            }
        }
    }

    /// Sample lines per language so the voice check sounds right.
    private var voiceSampleText: String {
        switch ttsSettings.language {
        case .vietnamese: return "Chào, mình là Clicky. Thử giọng nhé — nghe rõ không?"
        case .japanese: return "やあ、クリッキーだよ。声のテスト中。"
        case .korean: return "안녕, 나는 클리키야. 목소리 테스트 중이야."
        case .chineseSimplified: return "你好，我是 Clicky。正在测试声音。"
        case .spanish: return "Hola, soy Clicky. Probando mi voz, ¿me escuchas?"
        case .french: return "Salut, je suis Clicky. Test de la voix — tu m'entends ?"
        case .german: return "Hallo, ich bin Clicky. Sprachtest — hörst du mich?"
        case .portuguese: return "Oi, eu sou o Clicky. Testando minha voz, está me ouvindo?"
        case .italian: return "Ciao, sono Clicky. Prova vocale — mi senti?"
        case .russian: return "Привет, я Кликки. Проверка голоса — слышишь меня?"
        case .thai: return "สวัสดี ฉันคือ Clicky ทดสอบเสียง — ได้ยินไหม"
        case .hindi: return "नमस्ते, मैं Clicky हूँ। आवाज़ की जाँच — सुन रहे हो?"
        case .indonesian: return "Hai, aku Clicky. Tes suara — dengar tidak?"
        case .english: return "Hey, I'm Clicky. Voice check — can you hear me?"
        }
    }

    private func playVoiceSample() {
        companionManager.stopSpeaking()
        let text = voiceSampleText
        Task { @MainActor in
            try? await VoiceTTSSpeaker().speak(text)
        }
    }

    // MARK: - Model Picker

    private var modelPickerRow: some View {
        HStack {
            Text("Model")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)

            Spacer()

            // Every provider shows a dropdown of the models actually
            // available at that endpoint (populated by "Save & Test", the
            // panel's auto-load, or the per-kind fallback list).
            modelDropdownMenu
        }
        .padding(.vertical, 4)
    }

    /// Dropdown fed by the models fetched from the active provider's key —
    /// the "Models" button in the reference UI. When the live list is
    /// unavailable (server down, never tested), known catalogs fall back to
    /// kind.fallbackModels so the dropdown is never blank for no reason.
    private var modelDropdownMenu: some View {
        let kind = AIProviderSettings.shared.activeKind
        let fetched = providerSettings.availableModels[kind] ?? []
        let list = fetched.isEmpty ? kind.fallbackModels : fetched
        let wasFetched = providerSettings.availableModels[kind] != nil
        let current = companionManager.selectedModel

        return Menu {
            if list.isEmpty {
                if wasFetched {
                    Text("No models returned by this server")
                } else {
                    Text("No models yet — press Save & Test")
                }
            } else {
                ForEach(list, id: \.self) { id in
                    Button(action: { companionManager.setSelectedModel(id) }) {
                        if id == current {
                            Label(id, systemImage: "checkmark")
                        } else {
                            Text(id)
                        }
                    }
                }
            }
            Divider()
            Button("Refresh models") {
                Task { @MainActor in
                    await providerSettings.refreshModels(for: kind)
                    snapSelectedModelToList(kind)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(current.isEmpty ? "Select model…" : current)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DS.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(DS.Colors.textTertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
            .frame(maxWidth: 170)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .pointerCursor()
    }

    /// If the chosen model id vanished from the fetched list (stale default,
    /// different server), snap to the first available one so the next chat
    /// request can't fail on a model that no longer exists. The per-kind
    /// fallback catalog stands in when the live fetch hasn't happened.
    private func snapSelectedModelToList(_ kind: LLMProviderKind) {
        let fetched = providerSettings.availableModels[kind] ?? []
        let list = fetched.isEmpty ? kind.fallbackModels : fetched
        guard !list.isEmpty else { return }
        let current = companionManager.selectedModel
        if list.contains(current) { return }
        // Prefer the endpoint's own "auto" when it offers one (Clicky's
        // router, OpenRouter), else the first entry.
        let target = list.first { $0.lowercased().contains("auto") } ?? list[0]
        companionManager.setSelectedModel(target)
    }

    // MARK: - DM Farza Button

    private var dmFarzaButton: some View {
        Button(action: {
            if let url = URL(string: "https://x.com/farzatv") {
                NSWorkspace.shared.open(url)
            }
        }) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.fill")
                    .font(.system(size: 12, weight: .medium))

                VStack(alignment: .leading, spacing: 2) {
                    Text("Got feedback? DM me")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Bugs, ideas, anything — I read every message.")
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                }
            }
            .foregroundColor(DS.Colors.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Button(action: {
                NSApp.terminate(nil)
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .medium))
                    Text("Quit Clicky")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundColor(DS.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .pointerCursor()

            if companionManager.hasCompletedOnboarding {
                Spacer()

                Button(action: {
                    companionManager.replayOnboarding()
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.circle")
                            .font(.system(size: 11, weight: .medium))
                        Text("Watch Onboarding Again")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(DS.Colors.textTertiary)
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
    }

    // MARK: - Visual Helpers

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(DS.Colors.background)
            .shadow(color: Color.black.opacity(0.5), radius: 20, x: 0, y: 10)
            .shadow(color: Color.black.opacity(0.3), radius: 4, x: 0, y: 2)
    }

    private var statusDotColor: Color {
        if !companionManager.isOverlayVisible {
            return DS.Colors.textTertiary
        }
        switch companionManager.voiceState {
        case .idle:
            return DS.Colors.success
        case .listening:
            return DS.Colors.slate400
        case .processing, .responding:
            return DS.Colors.slate400
        }
    }

    private var statusText: String {
        if !companionManager.hasCompletedOnboarding || !companionManager.allPermissionsGranted {
            return "Setup"
        }
        if !companionManager.isOverlayVisible {
            return "Ready"
        }
        switch companionManager.voiceState {
        case .idle:
            return "Active"
        case .listening:
            return "Listening"
        case .processing:
            return "Processing"
        case .responding:
            return "Responding"
        }
    }

}
