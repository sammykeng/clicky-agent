//
//  AIDebugLog.swift
//  leanring-buddy
//
//  Central event bus for the AI Debug window. Every stage of the AI pipeline
//  (user input → screenshots → LLM stream → parsed actions → executor
//  results → TTS) posts entries here so the debug window can show what the
//  AI is actually doing, live.
//
//  Entry kinds:
//  - user         what the user said/typed
//  - stage        pipeline stage transitions with timings
//  - thinking     the AI's raw streamed response (before tag stripping) —
//                 its "thinking"; grows live while chunks arrive
//  - action       one parsed automation action about to run
//  - actionResult one executor result line (did it work?)
//  - tts          the spoken text
//  - error        anything that failed
//

import Combine
import Foundation

@MainActor
final class AIDebugLog: ObservableObject {
    static let shared = AIDebugLog()

    enum Kind: String {
        case user
        case stage
        case thinking
        case action
        case actionResult
        case tts
        case error

        var label: String {
            switch self {
            case .user: return "USER"
            case .stage: return "STAGE"
            case .thinking: return "AI"
            case .action: return "ACTION"
            case .actionResult: return "RESULT"
            case .tts: return "TTS"
            case .error: return "ERROR"
            }
        }
    }

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let timestamp = Date()
        let kind: Kind
        var text: String

        var timeText: String {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            return formatter.string(from: timestamp)
        }
    }

    @Published private(set) var entries: [Entry] = []

    /// Hard cap so a long session can't grow unbounded.
    private let maxEntries = 600
    /// Hard cap per entry text (screenshots of huge responses stay readable).
    private let maxEntryLength = 24_000

    private init() {}

    func log(_ kind: Kind, _ text: String) {
        appendEntry(Entry(kind: kind, text: trimmed(text)))
    }

    /// Convenience: logs a multi-line block under one entry.
    func logBlock(_ kind: Kind, _ lines: [String]) {
        guard !lines.isEmpty else { return }
        log(kind, lines.joined(separator: "\n"))
    }

    // MARK: - Streaming "thinking" support

    /// Streaming chunks arrive faster than SwiftUI should re-render.
    /// Appends are buffered and flushed at most every 100ms.
    private var pendingThinkingChunks: [UUID: String] = [:]
    private var thinkingFlushTimer: Timer?

    /// Starts a new (empty) AI "thinking" entry and returns its id. The
    /// caller feeds stream chunks into `appendThinking(_:to:)`.
    @discardableResult
    func beginThinkingEntry() -> UUID {
        let entry = Entry(kind: .thinking, text: "")
        appendEntry(entry, animate: false)
        return entry.id
    }

    func appendThinking(_ chunk: String, to id: UUID) {
        guard !chunk.isEmpty else { return }
        pendingThinkingChunks[id, default: ""] += chunk
        guard thinkingFlushTimer == nil else { return }
        thinkingFlushTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushThinking()
            }
        }
    }

    private func flushThinking() {
        thinkingFlushTimer = nil
        guard !pendingThinkingChunks.isEmpty else { return }
        let chunks = pendingThinkingChunks
        pendingThinkingChunks.removeAll()

        for (id, chunk) in chunks {
            guard let index = entries.firstIndex(where: { $0.id == id }) else { continue }
            var text = entries[index].text
            text += chunk
            entries[index].text = trimmed(text)
        }
    }

    // MARK: - Private

    private func appendEntry(_ entry: Entry, animate: Bool = true) {
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    private func trimmed(_ text: String) -> String {
        guard text.count > maxEntryLength else { return text }
        let suffix = "\n… (truncated, \(text.count - maxEntryLength) chars hidden)"
        return String(text.suffix(maxEntryLength)) + suffix
    }

    func clear() {
        entries.removeAll()
        pendingThinkingChunks.removeAll()
    }
}

/// Converts accumulated-text callbacks into incremental chunks. The LLM
/// streaming API reports the FULL text so far; the debug log wants only the
/// new characters. Thread-safe: the callback may run from any queue.
final class AIDebugStreamDiffTracker: @unchecked Sendable {
    private var lastLength = 0
    private let lock = NSLock()

    func diff(_ accumulatedText: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard accumulatedText.count > lastLength else { return nil }
        let chunk = String(accumulatedText.dropFirst(lastLength))
        lastLength = accumulatedText.count
        return chunk
    }
}

extension Notification.Name {
    static let clickyToggleDebugWindow = Notification.Name("clickyToggleDebugWindow")
}
