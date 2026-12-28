//
//  AIDebugWindow.swift
//  leanring-buddy
//
//  A floating debug window showing the AI pipeline live: what the user said,
//  what the AI streamed back (its "thinking"), every automation action it
//  parsed, the executor's result for each action, the spoken text, and any
//  errors. Opened from the "Debug" button in the menu bar panel or via the
//  clickyToggleDebugWindow notification.
//

import AppKit
import SwiftUI

// MARK: - Window controller

@MainActor
final class AIDebugWindowController {
    static let shared = AIDebugWindowController()

    private var panel: NSPanel?
    private var notificationObserver: NSObjectProtocol?

    private init() {
        notificationObserver = NotificationCenter.default.addObserver(
            forName: .clickyToggleDebugWindow,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.toggle()
            }
        }
    }

    deinit {
        if let observer = notificationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func toggle() {
        if panel?.isVisible == true {
            hide()
        } else {
            show()
        }
    }

    func show() {
        if panel == nil {
            panel = makePanel()
        }
        guard let panel else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 740),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Clicky Debug — AI Pipeline"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 420, height: 320)

        // Bottom-right corner by default (out of the way of the menu bar panel).
        if let screen = NSScreen.main?.visibleFrame {
            let width: CGFloat = 680
            let origin = NSPoint(
                x: screen.maxX - width - 24,
                y: screen.minY + 24
            )
            panel.setFrameOrigin(origin)
        }

        let hostingView = NSHostingView(rootView: AIDebugWindowView())
        panel.contentView = hostingView
        return panel
    }
}

// MARK: - SwiftUI content

struct AIDebugWindowView: View {
    @ObservedObject private var debugLog = AIDebugLog.shared
    @ObservedObject private var elementBoxes = ElementBoxesOverlayController.shared
    @State private var isAutoScrollEnabled = true
    @State private var filterKinds: Set<AIDebugLog.Kind> = Set(AIDebugLog.Kind.allCases)

    var body: some View {
        VStack(spacing: 0) {
            toolbar

            Divider()
                .background(DS.Colors.borderSubtle)

            filterRow

            Divider()
                .background(DS.Colors.borderSubtle)

            if debugLog.entries.isEmpty {
                emptyState
            } else {
                entryList
            }
        }
        .background(DS.Colors.background)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Image(systemName: "ant.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(DS.Colors.accent)

            Text("AI PIPELINE")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(DS.Colors.textPrimary)

            Text("\(debugLog.entries.count) events")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)

            Spacer()

            toggleButton(
                title: isAutoScrollEnabled ? "auto-scroll: on" : "auto-scroll: off",
                systemImage: "arrow.down.to.line"
            ) {
                isAutoScrollEnabled.toggle()
            }

            elementBoxesButton

            buildInfoButton

            copyButton

            clearButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// Persistent on/off toggle for the live element-boxes overlay. The
    /// count suffix comes from the last AX walk, so a ticking number is the
    /// visual proof the refresh loop is running. Toggling off only clears
    /// the overlay — the AI pipeline's inventory is untouched.
    private var elementBoxesButton: some View {
        Button(action: { elementBoxes.toggle() }) {
            HStack(spacing: 4) {
                Image(systemName: elementBoxes.isEnabled ? "square.dashed.inset.filled" : "square.dashed")
                    .font(.system(size: 9, weight: .semibold))
                Text(
                    elementBoxes.isEnabled
                        ? "element boxes: on · \(elementBoxes.lastElementCount)"
                        : "element boxes: off"
                )
                .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(elementBoxes.isEnabled ? Color(hex: "#22d3ee") : DS.Colors.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(Color.white.opacity(elementBoxes.isEnabled ? 0.16 : 0.08))
            )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    /// Prints the exact build timestamp of the RUNNING binary into the log —
    /// instant proof of which build the user is actually on after a patch.
    private var buildInfoButton: some View {
        toggleButton(title: "build info", systemImage: "hammer") {
            logBuildInfo()
        }
    }

    private func logBuildInfo() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss dd/MM/yyyy"

        // The executable's mtime == when the binary was linked. If this
        // matches the time the last build ran, the user is on the fresh build.
        var line = "latest update (build time): n/a"
        if let url = Bundle.main.executableURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let built = attrs[.modificationDate] as? Date {
            line = "latest update (build time): \(formatter.string(from: built))"
        }

        // Process start time from kernel uptime — proves the running app was
        // launched after (or at) the build time, not an old stale instance.
        let started = Date().addingTimeInterval(-ProcessInfo.processInfo.systemUptime)
        line += " · app started: \(formatter.string(from: started))"
        line += " · now: \(formatter.string(from: Date()))"

        AIDebugLog.shared.log(.stage, line)
    }

    private func toggleButton(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundColor(DS.Colors.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(Color.white.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    private var copyButton: some View {
        toggleButton(title: "copy", systemImage: "doc.on.doc") {
            copyAllToPasteboard()
        }
    }

    private var clearButton: some View {
        toggleButton(title: "clear", systemImage: "trash") {
            debugLog.clear()
        }
    }

    // MARK: Filter chips

    private var filterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(AIDebugLog.Kind.allCases, id: \.rawValue) { kind in
                    Button(action: {
                        if filterKinds.contains(kind) {
                            // Always keep at least one kind visible
                            if filterKinds.count > 1 {
                                filterKinds.remove(kind)
                            }
                        } else {
                            filterKinds.insert(kind)
                        }
                    }) {
                        Text(kind.label)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(
                                filterKinds.contains(kind)
                                    ? Color.white.opacity(0.92)
                                    : DS.Colors.textTertiary
                            )
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(
                                    filterKinds.contains(kind)
                                        ? self.color(for: kind).opacity(0.75)
                                        : Color.white.opacity(0.06)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    // MARK: List

    private var entryList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(filteredEntries) { entry in
                        entryRow(entry)
                            .id(entry.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .onChange(of: debugLog.entries.count) { _, _ in
                guard isAutoScrollEnabled,
                      let lastID = filteredEntries.last?.id else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(lastID, anchor: .bottom)
                }
            }
            .onChange(of: debugLog.entries.last?.text) { _, _ in
                // Streaming text grows inside the last entry — keep it pinned.
                guard isAutoScrollEnabled,
                      let lastID = filteredEntries.last?.id else { return }
                proxy.scrollTo(lastID, anchor: .bottom)
            }
        }
    }

    private var filteredEntries: [AIDebugLog.Entry] {
        debugLog.entries.filter { filterKinds.contains($0.kind) }
    }

    private func entryRow(_ entry: AIDebugLog.Entry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(entry.timeText)
                    .font(.system(size: 9, weight: .regular, design: .monospaced))
                    .foregroundColor(DS.Colors.textTertiary)
                Text(entry.kind.label)
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.92))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3)
                            .fill(color(for: entry.kind).opacity(0.8))
                    )
            }
            .frame(width: 74, alignment: .trailing)

            Text(entry.text.isEmpty ? "…" : entry.text)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundColor(textColor(for: entry.kind))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(color(for: entry.kind).opacity(0.05))
        )
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "scope")
                .font(.system(size: 28))
                .foregroundColor(DS.Colors.textTertiary)
            Text("No AI activity yet")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
            Text("Hold ctrl+option to talk, or open the chat bar (option+shift). Everything the AI does shows up here live.")
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Helpers

    private func copyAllToPasteboard() {
        let text = debugLog.entries.map { entry in
            "[\(entry.timeText)] \(entry.kind.label): \(entry.text)"
        }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func color(for kind: AIDebugLog.Kind) -> Color {
        switch kind {
        case .user: return Color(hex: "#4A90D9")
        case .stage: return Color(hex: "#8E8E93")
        case .thinking: return Color(hex: "#9B59B6")
        case .action: return Color(hex: "#E67E22")
        case .actionResult: return Color(hex: "#27AE60")
        case .tts: return Color(hex: "#16A085")
        case .error: return Color(hex: "#E74C3C")
        }
    }

    private func textColor(for kind: AIDebugLog.Kind) -> Color {
        switch kind {
        case .error:
            return Color(hex: "#FF8A80")
        case .thinking:
            return Color(hex: "#D7BDE2")
        default:
            return DS.Colors.textPrimary
        }
    }
}

extension AIDebugLog.Kind {
    static let allCases: [AIDebugLog.Kind] = [
        .user, .stage, .thinking, .action, .actionResult, .tts, .error
    ]
}
