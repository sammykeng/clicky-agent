//
//  BuddyChatBarWindow.swift
//  leanring-buddy
//
//  A small floating input bar at the bottom-center of the screen where the
//  user types a message for Clicky (same AI pipeline as push-to-talk:
//  screenshot + response overlay + TTS). Toggled by BuddyChatBarShortcut.
//
//  Uses the same NSPanel pattern as MenuBarPanelManager — borderless,
//  non-activating, can-become-key so the text field can take focus without
//  stealing the user's app.
//
//  THREADING NOTE: the text lives in BuddyChatBarTextModel — a plain
//  ObservableObject owned by this window class. The SwiftUI view observes
//  it via @ObservedObject. NEVER create a Binding whose get reads
//  hostingView?.rootView.<the same binding> — that is self-referential and
//  recurses until the stack overflows (the crash that killed the app every
//  time chat mode opened).
//

import AppKit
import Combine
import SwiftUI

// MARK: - Text model (single source of truth)

@MainActor
final class BuddyChatBarTextModel: ObservableObject {
    @Published var text: String = ""
}

// MARK: - SwiftUI content

struct BuddyChatBarView: View {
    @ObservedObject var textModel: BuddyChatBarTextModel
    var onSubmit: () -> Void
    var onClose: () -> Void

    @FocusState private var isFieldFocused: Bool

    private var trimmedText: String {
        textModel.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(DS.Colors.accent)
                .padding(.leading, 14)

            TextField(
                "Ask Clicky anything…",
                text: $textModel.text,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .foregroundColor(DS.Colors.textPrimary)
            .focused($isFieldFocused)
            .lineLimit(1...4)
            .onSubmit(onSubmit)

            Button(action: onSubmit) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(
                        trimmedText.isEmpty
                            ? DS.Colors.textTertiary
                            : DS.Colors.accent
                    )
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .disabled(trimmedText.isEmpty)
            .padding(.trailing, 6)
        }
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DS.Colors.background)
                .shadow(color: Color.black.opacity(0.55), radius: 22, x: 0, y: 10)
                .shadow(color: Color.black.opacity(0.3), radius: 4, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(DS.Colors.borderSubtle, lineWidth: 1)
        )
        .padding(.horizontal, 6)
        .onExitCommand(perform: onClose)
        .onAppear { isFieldFocused = true }
        .onChange(of: textModel.text) { _ in isFieldFocused = true }
    }
}

// MARK: - Window wrapper

@MainActor
final class BuddyChatBarWindow {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<BuddyChatBarView>?
    private let textModel = BuddyChatBarTextModel()

    var onSubmit: ((String) -> Void)?
    var onClose: (() -> Void)?

    private(set) var isVisible = false

    func show() {
        if panel == nil {
            createPanel()
        }

        positionAtBottomCenter()

        panel?.makeKeyAndOrderFront(nil)
        panel?.orderFrontRegardless()
        isVisible = true
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
    }

    func setInputText(_ text: String) {
        textModel.text = text
    }

    // MARK: - Setup

    private class ChatBarPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private func createPanel() {
        let chatBarView = BuddyChatBarView(
            textModel: textModel,
            onSubmit: { [weak self] in self?.handleSubmit() },
            onClose: { [weak self] in self?.handleClose() }
        )

        let hosting = NSHostingView(rootView: chatBarView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = .clear
        hosting.frame = NSRect(x: 0, y: 0, width: Self.barWidth, height: Self.barHeight)

        let chatBarPanel = ChatBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.barWidth, height: Self.barHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        chatBarPanel.isFloatingPanel = true
        chatBarPanel.level = .floating
        chatBarPanel.isOpaque = false
        chatBarPanel.backgroundColor = .clear
        chatBarPanel.hasShadow = false
        chatBarPanel.hidesOnDeactivate = false
        chatBarPanel.isExcludedFromWindowsMenu = true
        chatBarPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        chatBarPanel.isMovableByWindowBackground = false
        chatBarPanel.titleVisibility = .hidden
        chatBarPanel.titlebarAppearsTransparent = true
        chatBarPanel.contentView = hosting

        panel = chatBarPanel
        hostingView = hosting
    }

    private func handleSubmit() {
        let text = textModel.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        setInputText("")
        onSubmit?(text)
    }

    private func handleClose() {
        onClose?()
    }

    private func positionAtBottomCenter() {
        guard let panel else { return }

        // Bottom-center of the main screen, like a command palette
        guard let visibleFrame = NSScreen.main?.visibleFrame else { return }
        let x = visibleFrame.midX - Self.barWidth / 2
        let y = visibleFrame.minY + 36
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private static let barWidth: CGFloat = 460
    private static let barHeight: CGFloat = 54
}
