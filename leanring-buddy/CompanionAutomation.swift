//
//  CompanionAutomation.swift
//  leanring-buddy
//
//  Tag-protocol parser for computer-control actions appended to Claude's
//  response. Follows the same pattern as the existing [POINT:x,y:label] tag:
//  the model writes bracket tags at the end of its spoken text and this
//  parser turns them into an ordered action list. Parsing is pure Foundation
//  so it can be unit-tested standalone.
//
//  Supported tags (one per action, executed in order):
//    [POINT:none] | [POINT:x,y:label][:screenN]
//    [MOVE:x,y][:screenN]
//    [CLICK:x,y:left|right|double][:screenN]
//    [ELCLICK:index[:left|right|double]]  — click the exact center of ui
//      element #index from the accessibility inventory appended to the
//      user message (pixel-exact; preferred over coordinate clicks).
//    [ELPOINT:index] — fly the buddy to the exact center of ui element
//      #index (guided mode; no click). Prefer over [POINT:x,y] whenever
//      the target is listed in the inventory.
//    [GUIDE:wait] | [GUIDE:done] — buddy-flying session control.
//    [TYPE:text]
//    [KEY:cmd+shift+t]
//    [SCROLL:x,y:down|up|left|right:amount][:screenN]
//    [WAIT:ms]                          — pause between actions (UI settle)
//    [DRAG:x1,y1,x2,y2[:durationMs]][:screenN] — press, glide, release
//    [OPEN:App Name]
//    [URL:https://example.com]
//    [DRAW:shape:x1,y1,x2,y2[:colorname]]  (text: [DRAW:text:x,y:message])
//
//  The executor glides the cursor smoothly (eased, animated) to every target
//  — move/click/scroll/drag never teleport the pointer.
//  Tag scanning uses a balanced-bracket scanner, not a simple regex, so a
//  payload may itself contain '[' / ']' (e.g. JSON).
//

import AppKit
import Foundation

// MARK: - Draw spec

struct CompanionDrawElement {
    enum Shape: String {
        case line, arrow, circle, ellipse, rect, path, text, highlight
    }

    /// Points in screenshot pixel space (top-left origin) of the target screen.
    /// arrow/line: [start, end]. circle/ellipse/rect/highlight: [topLeft, bottomRight].
    /// path: polyline points. text: [position].
    let points: [[CGFloat]]
    let shape: Shape
    let colorHex: String
    let width: CGFloat
    let text: String?
    let fontSize: CGFloat

    static func parse(_ dict: [String: Any]) -> CompanionDrawElement? {
        guard let rawPoints = dict["points"] as? [[Any]] else { return nil }
        let points: [[CGFloat]] = rawPoints.map { pair in
            pair.map { value in
                if let d = value as? Double { return CGFloat(d) }
                if let i = value as? Int { return CGFloat(i) }
                return 0
            }
        }
        guard !points.isEmpty else { return nil }

        let shapeRaw = dict["shape"] as? String ?? "arrow"
        let shape = Shape(rawValue: shapeRaw) ?? .arrow
        let color = dict["color"] as? String ?? "#94a3b8"
        let width = (dict["width"] as? Double).map { CGFloat($0) } ?? 4
        let text = dict["text"] as? String
        let fontSize = (dict["fontSize"] as? Double).map { CGFloat($0) } ?? 20
        return CompanionDrawElement(
            points: points,
            shape: shape,
            colorHex: color,
            width: width,
            text: text,
            fontSize: fontSize
        )
    }
}

struct CompanionDrawSpec {
    let elements: [CompanionDrawElement]
    /// Seconds the drawing stays on screen before fading out.
    let ttl: TimeInterval
    /// 1-based screen number from Claude's image labels; nil = cursor screen.
    let screenNumber: Int?

    /// Friendly color names the LLM can use in compact DRAW payloads.
    static let colorNames: [String: String] = [
        "red": "#ef4444", "green": "#22c55e", "blue": "#3b82f6",
        "yellow": "#eab308", "orange": "#f97316", "pink": "#ec4899",
        "purple": "#a855f7", "cyan": "#06b6d4", "white": "#f8fafc",
        "slate": "#94a3b8",
    ]

    /// Parses a compact payload like "circle:300,200,340,236" or
    /// "arrow:100,100,400,300:red" or "text:300,200:missing semicolon here!".
    /// Coordinates are in screenshot pixel space, comma-separated, in pairs.
    static func parse(compactString: String) -> CompanionDrawSpec? {
        let parts = compactString
            .components(separatedBy: ":")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let shapeRaw = parts.first?.lowercased(), !shapeRaw.isEmpty else { return nil }

        // text: [DRAW:text:x,y:message with : colons allowed]
        if shapeRaw == "text" {
            guard parts.count >= 3 else { return nil }
            let coords = parts[1].components(separatedBy: ",")
            guard coords.count >= 2, let x = Double(coords[0]), let y = Double(coords[1]) else { return nil }
            let message = parts.dropFirst(2).joined(separator: ":")
            guard !message.isEmpty else { return nil }
            let element = CompanionDrawElement(
                points: [[CGFloat(x), CGFloat(y)]],
                shape: .text,
                colorHex: "#94a3b8",
                width: 4,
                text: message,
                fontSize: 22
            )
            return CompanionDrawSpec(elements: [element], ttl: 10, screenNumber: nil)
        }

        guard let shape = CompanionDrawElement.Shape(rawValue: shapeRaw) else { return nil }

        // Optional trailing color name: "circle:300,200,340,236:red"
        var colorName = "slate"
        var coordBlob = parts.count >= 2 ? parts[1] : ""
        if parts.count >= 3, colorNames[parts[2].lowercased()] != nil {
            colorName = parts[2].lowercased()
            coordBlob = parts[1]
        }

        let numbers = coordBlob
            .components(separatedBy: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !numbers.isEmpty, numbers.count % 2 == 0 else { return nil }

        let points: [[CGFloat]] = stride(from: 0, to: numbers.count, by: 2).map {
            [CGFloat(numbers[$0]), CGFloat(numbers[$0 + 1])]
        }

        switch shape {
        case .line, .arrow, .circle, .ellipse, .rect, .highlight:
            guard points.count == 2 else { return nil }
        case .path:
            guard points.count >= 2 else { return nil }
        case .text:
            return nil // handled above
        }

        let element = CompanionDrawElement(
            points: points,
            shape: shape,
            colorHex: colorNames[colorName] ?? "#94a3b8",
            width: 4,
            text: nil,
            fontSize: 22
        )
        return CompanionDrawSpec(elements: [element], ttl: 10, screenNumber: nil)
    }

    static func parse(jsonString: String) -> CompanionDrawSpec? {
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data),
              let dict = root as? [String: Any] else { return nil }

        guard let rawElements = dict["elements"] as? [[String: Any]] else { return nil }
        let elements = rawElements.compactMap { CompanionDrawElement.parse($0) }
        guard !elements.isEmpty else { return nil }

        let ttl = (dict["ttl"] as? Double) ?? 10
        let screenNumber = dict["screen"] as? Int
        return CompanionDrawSpec(elements: elements, ttl: max(2, min(ttl, 60)), screenNumber: screenNumber)
    }
}

// MARK: - Action model

enum CompanionClickKind: String {
    case left, right, double
}

enum CompanionAutomationAction {
    case point(x: Int, y: Int, label: String?, screenNumber: Int?)
    /// Fly the buddy to the exact center of inventory element #index (no click).
    case elementPoint(index: Int)
    case move(x: Int, y: Int, screenNumber: Int?)
    case click(x: Int, y: Int, kind: CompanionClickKind, screenNumber: Int?)
    case elementClick(index: Int, kind: CompanionClickKind)
    /// Verification verdict from the after-action self-check. Executor treats
    /// it as a no-op; the verification loop in CompanionManager consumes it.
    case verify(status: String)
    /// Buddy-flying session markers. `wait` = hold point until the user
    /// approaches; `done` = guided goal finished.
    case guide(status: String)
    case typeText(String)
    case keyCombo(String)
    case scroll(x: Int, y: Int, direction: String, amount: Int, screenNumber: Int?)
    case wait(ms: Int)
    case drag(x1: Int, y1: Int, x2: Int, y2: Int, durationMs: Int, screenNumber: Int?)
    case openApp(String)
    case openURL(String)
    case draw(CompanionDrawSpec)
}

// MARK: - Screen info (decoupled from CompanionScreenCapture for testability)

struct CompanionScreenInfo {
    let screenshotWidthInPixels: CGFloat
    let screenshotHeightInPixels: CGFloat
    let displayWidthInPoints: CGFloat
    let displayHeightInPoints: CGFloat
    /// AppKit global frame (bottom-left origin) of the display.
    let displayFrame: CGRect
    let isCursorScreen: Bool
}

// MARK: - Parser

struct CompanionAutomationParseResult {
    /// Response text with all tags removed — this is what gets spoken.
    let spokenText: String
    /// All parsed actions in document order.
    let actions: [CompanionAutomationAction]
    /// True when at least one action tag (beyond POINT) was found.
    let hadAutomationTags: Bool
}

enum CompanionAutomation {
    static let supportedVerbs: Set<String> = [
        "POINT", "ELPOINT", "MOVE", "CLICK", "ELCLICK", "SCROLL", "TYPE", "KEY",
        "OPEN", "URL", "DRAW", "WAIT", "DRAG", "VERIFY", "GUIDE",
    ]

    /// Tags that never count as "the AI is controlling the computer".
    private static func isNonControllingAction(_ action: CompanionAutomationAction) -> Bool {
        switch action {
        case .point, .elementPoint, .guide, .verify, .draw, .wait:
            return true
        default:
            return false
        }
    }

    static func parse(from responseText: String) -> CompanionAutomationParseResult {
        var actions: [CompanionAutomationAction] = []
        var hadAutomation = false
        var spoken = responseText

        // Balanced-bracket scan: finds "[VERB:" then consumes until the
        // matching "]" counting nesting, so payloads may contain brackets
        // (e.g. JSON) — a plain regex cannot handle that.
        var cursor = spoken.startIndex
        var tagRanges: [Range<String.Index>] = []
        while let open = spoken.range(of: "[", range: cursor..<spoken.endIndex) {
            guard let colon = spoken.range(of: ":", range: open.upperBound..<spoken.endIndex) else { break }
            let verb = String(spoken[open.upperBound..<colon.lowerBound])
                .trimmingCharacters(in: .whitespaces)
                .uppercased()
            guard supportedVerbs.contains(verb) else {
                cursor = open.upperBound
                continue
            }

            var depth = 1
            var scan = colon.upperBound
            var closeIndex: String.Index?
            while scan < spoken.endIndex {
                let ch = spoken[scan]
                if ch == "[" { depth += 1 }
                else if ch == "]" {
                    depth -= 1
                    if depth == 0 { closeIndex = scan; break }
                }
                scan = spoken.index(after: scan)
            }
            guard let closeIndex else {
                cursor = open.upperBound
                continue
            }

            let payload = String(spoken[colon.upperBound..<closeIndex])
            if let action = parseAction(verb: verb, payload: payload) {
                if !isNonControllingAction(action) { hadAutomation = true }
                actions.append(action)
            }
            tagRanges.append(open.lowerBound..<spoken.index(after: closeIndex))
            cursor = spoken.index(after: closeIndex)
        }

        // Strip every matched tag from the spoken text (reversed → indices stay valid).
        for range in tagRanges.reversed() {
            spoken.removeSubrange(range)
        }
        // Collapse stray whitespace left behind at the end.
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)

        return CompanionAutomationParseResult(
            spokenText: trimmed.isEmpty ? responseText.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed,
            actions: actions,
            hadAutomationTags: hadAutomation
        )
    }

    private static func parseAction(verb: String, payload rawPayload: String) -> CompanionAutomationAction? {
        let payload = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return nil }

        switch verb {
        case "POINT":
            return parsePoint(payload)
        case "ELPOINT":
            return parseElementPoint(payload)
        case "MOVE":
            return parseMove(payload)
        case "CLICK":
            return parseClick(payload)
        case "ELCLICK":
            return parseElementClick(payload)
        case "VERIFY":
            return parseVerify(payload)
        case "GUIDE":
            return parseGuide(payload)
        case "TYPE":
            // Payload was trimmed — keep interior whitespace (including newlines).
            return .typeText(rawPayload.trimmingCharacters(in: .whitespaces))
        case "KEY":
            return .keyCombo(payload.lowercased())
        case "SCROLL":
            return parseScroll(payload)
        case "WAIT":
            return parseWait(payload)
        case "DRAG":
            return parseDrag(payload)
        case "OPEN":
            return .openApp(payload)
        case "URL":
            return .openURL(payload)
        case "DRAW":
            // Compact: "circle:300,200,340,236" | "text:300,200:hello!"
            // JSON payload is still accepted for forward compatibility.
            if payload.hasPrefix("{") {
                guard let spec = CompanionDrawSpec.parse(jsonString: payload) else { return nil }
                return .draw(spec)
            }
            guard let spec = CompanionDrawSpec.parse(compactString: payload) else { return nil }
            return .draw(spec)
        default:
            return nil
        }
    }

    /// "none" | "x,y" | "x,y:label" | "x,y:label:screen2"
    private static func parsePoint(_ payload: String) -> CompanionAutomationAction? {
        guard payload.lowercased() != "none" else { return nil }
        let parts = payload.components(separatedBy: ":")
        guard parts.count >= 1 else { return nil }

        let coords = parts[0].components(separatedBy: ",")
        guard coords.count == 2, let x = Int(coords[0].trimmingCharacters(in: .whitespaces)),
              let y = Int(coords[1].trimmingCharacters(in: .whitespaces)) else { return nil }

        var label: String?
        var screenNumber: Int?
        if parts.count >= 2, !parts[1].isEmpty {
            label = parts[1].trimmingCharacters(in: .whitespaces)
        }
        if parts.count >= 3, let parsed = parseScreenNumber(parts[2]) {
            screenNumber = parsed
        }
        return .point(x: x, y: y, label: label, screenNumber: screenNumber)
    }

    /// "x,y" | "x,y:screen2"
    private static func parseMove(_ payload: String) -> CompanionAutomationAction? {
        let (coords, screenNumber) = splitTrailingScreen(payload, minParts: 1)
        guard let (x, y) = parseCoords(coords) else { return nil }
        return .move(x: x, y: y, screenNumber: screenNumber)
    }

    /// "x,y" | "x,y:right" | "x,y:double:screen2"
    private static func parseClick(_ payload: String) -> CompanionAutomationAction? {
        let parts = payload.components(separatedBy: ":")
        guard parts.count >= 1, let (x, y) = parseCoords(parts[0]) else { return nil }

        var kind = CompanionClickKind.left
        var screenNumber: Int?
        for part in parts.dropFirst() where !part.isEmpty {
            if let parsed = parseScreenNumber(part) {
                screenNumber = parsed
            } else if let parsedKind = CompanionClickKind(rawValue: part.lowercased()) {
                kind = parsedKind
            }
        }
        return .click(x: x, y: y, kind: kind, screenNumber: screenNumber)
    }

    /// "index" | "index:right" | "index:double" — click the exact center of
    /// ui element #index from the ScreenUIElement inventory. No screen number:
    /// the element carries its own screen.
    private static func parseElementClick(_ payload: String) -> CompanionAutomationAction? {
        let parts = payload.components(separatedBy: ":")
        guard let index = Int(parts[0].trimmingCharacters(in: .whitespaces)), index >= 1, index <= 9_999 else {
            return nil
        }
        var kind = CompanionClickKind.left
        for part in parts.dropFirst() where !part.isEmpty {
            if let parsedKind = CompanionClickKind(rawValue: part.lowercased()) {
                kind = parsedKind
            }
        }
        return .elementClick(index: index, kind: kind)
    }

    /// "index" — fly the buddy to the exact center of inventory element #index.
    private static func parseElementPoint(_ payload: String) -> CompanionAutomationAction? {
        let token = payload
            .components(separatedBy: ":").first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard let index = Int(token), index >= 1, index <= 9_999 else { return nil }
        return .elementPoint(index: index)
    }

    /// "done" | "manual" | "done:some reason" — the after-action verdict tag.
    private static func parseVerify(_ payload: String) -> CompanionAutomationAction? {
        let status = payload
            .components(separatedBy: ":").first?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        guard !status.isEmpty, status.count <= 32 else { return nil }
        return .verify(status: status)
    }

    /// "wait" | "done" — buddy-flying session control.
    private static func parseGuide(_ payload: String) -> CompanionAutomationAction? {
        let status = payload
            .components(separatedBy: ":").first?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        guard status == "wait" || status == "done" else { return nil }
        return .guide(status: status)
    }

    /// "x,y:down:5" | "x,y:up:3:screen2" | short form "-120" | "5" | "up"
    /// (short form = vertical scroll at the current cursor position)
    private static func parseScroll(_ payload: String) -> CompanionAutomationAction? {
        let parts = payload.components(separatedBy: ":")

        if parts.count == 1 {
            let token = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            var direction = "down"
            var amount = 0
            if let n = Int(token) {
                direction = n < 0 ? "up" : "down"
                amount = abs(n)
            } else if ["up", "down"].contains(token) {
                direction = token
                amount = 5
            } else {
                return nil
            }
            // x,y = -1 marks "use current cursor position" for the executor.
            return .scroll(x: -1, y: -1, direction: direction, amount: max(1, min(amount, 30)), screenNumber: nil)
        }

        guard parts.count >= 3, let (x, y) = parseCoords(parts[0]) else { return nil }

        let direction = parts[1].lowercased()
        guard ["up", "down", "left", "right"].contains(direction) else { return nil }
        guard let amount = Int(parts[2].trimmingCharacters(in: .whitespaces)) else { return nil }

        var screenNumber: Int?
        if parts.count >= 4, let parsed = parseScreenNumber(parts[3]) {
            screenNumber = parsed
        }
        return .scroll(x: x, y: y, direction: direction, amount: max(1, min(abs(amount), 30)), screenNumber: screenNumber)
    }

    /// "ms" — pause between actions so apps can settle. Clamped to 50...10_000.
    private static func parseWait(_ payload: String) -> CompanionAutomationAction? {
        guard let ms = Int(payload.trimmingCharacters(in: .whitespaces)) else { return nil }
        return .wait(ms: max(50, min(ms, 10_000)))
    }

    /// "x1,y1,x2,y2" | "x1,y1,x2,y2:durationMs" | "x1,y1,x2,y2:durationMs:screen2"
    /// (screenN is always the trailing part, same rule as the other tags)
    private static func parseDrag(_ payload: String) -> CompanionAutomationAction? {
        let (head, screenNumber) = splitTrailingScreen(payload, minParts: 1)
        let parts = head.components(separatedBy: ":")
        guard parts.count >= 2, parts.count <= 3 else { return nil }
        guard let (x1, y1) = parseCoords(parts[0]),
              let (x2, y2) = parseCoords(parts[1]) else { return nil }

        var durationMs = 600
        if parts.count == 3, let d = Int(parts[2].trimmingCharacters(in: .whitespaces)) {
            durationMs = max(50, min(d, 10_000))
        }
        return .drag(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: durationMs, screenNumber: screenNumber)
    }

    // MARK: Payload helpers

    private static func parseCoords(_ raw: String) -> (Int, Int)? {
        let coords = raw.components(separatedBy: ",")
        guard coords.count == 2,
              let x = Int(coords[0].trimmingCharacters(in: .whitespaces)),
              let y = Int(coords[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        return (x, y)
    }

    /// Returns (payloadHead, screenNumber) when the last ":"-part is "screenN".
    private static func splitTrailingScreen(_ payload: String, minParts: Int) -> (String, Int?) {
        let parts = payload.components(separatedBy: ":")
        if parts.count > minParts, let screenNumber = parseScreenNumber(parts.last ?? "") {
            return (parts.dropLast().joined(separator: ":"), screenNumber)
        }
        return (payload, nil)
    }

    private static func parseScreenNumber(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.hasPrefix("screen"), let n = Int(trimmed.dropFirst("screen".count)), n >= 1 else { return nil }
        return n
    }

    // MARK: - Screen selection + coordinate conversion

    /// One-line human-readable summary of an action (logging/tests).
    static func describe(_ action: CompanionAutomationAction) -> String {
        switch action {
        case .point(let x, let y, let label, let screenNumber):
            return "point(\(x),\(y) screen:\(screenNumber ?? 1)) \(label ?? "")"
        case .elementPoint(let index):
            return "elpoint(#\(index))"
        case .move(let x, let y, let screenNumber):
            return "move(\(x),\(y) screen:\(screenNumber ?? 1))"
        case .click(let x, let y, let kind, let screenNumber):
            return "click(\(x),\(y) \(kind.rawValue) screen:\(screenNumber ?? 1))"
        case .elementClick(let index, let kind):
            return "elclick(#\(index) \(kind.rawValue))"
        case .verify(let status):
            return "verify(\(status))"
        case .guide(let status):
            return "guide(\(status))"
        case .typeText(let text):
            return "type(\"\(text.prefix(40))\")"
        case .keyCombo(let combo):
            return "key(\(combo))"
        case .scroll(let x, let y, let direction, let amount, let screenNumber):
            return "scroll(\(x),\(y) \(direction) \(amount) screen:\(screenNumber ?? 1))"
        case .wait(let ms):
            return "wait(\(ms)ms)"
        case .drag(let x1, let y1, let x2, let y2, let durationMs, let screenNumber):
            return "drag((\(x1),\(y1))→(\(x2),\(y2)) \(durationMs)ms screen:\(screenNumber ?? 1))"
        case .openApp(let name):
            return "openApp(\(name))"
        case .openURL(let url):
            return "openURL(\(url))"
        case .draw(let spec):
            return "draw(\(spec.elements.count) element(s) ttl:\(Int(spec.ttl)) screen:\(spec.screenNumber ?? 1))"
        }
    }

    /// Claude's screen number (1-based, from image labels) → screen info.
    /// nil/unknown falls back to the cursor's screen, then the first screen.
    static func pickScreen(_ screenNumber: Int?, screens: [CompanionScreenInfo]) -> CompanionScreenInfo? {
        if let screenNumber, screenNumber >= 1, screenNumber <= screens.count {
            return screens[screenNumber - 1]
        }
        return screens.first(where: { $0.isCursorScreen }) ?? screens.first
    }

    /// Screenshot pixel coords (top-left origin) → AppKit global coords
    /// (bottom-left origin) — the space the buddy overlay uses.
    static func appKitPoint(x: CGFloat, y: CGFloat, screenNumber: Int?, screens: [CompanionScreenInfo]) -> CGPoint? {
        guard let info = pickScreen(screenNumber, screens: screens) else { return nil }
        return appKitPoint(x: x, y: y, info: info)
    }

    static func appKitPoint(x: CGFloat, y: CGFloat, info: CompanionScreenInfo) -> CGPoint? {
        guard info.screenshotWidthInPixels > 0, info.screenshotHeightInPixels > 0 else { return nil }

        let clampedX = max(0, min(x, info.screenshotWidthInPixels))
        let clampedY = max(0, min(y, info.screenshotHeightInPixels))

        let displayLocalX = clampedX * (info.displayWidthInPoints / info.screenshotWidthInPixels)
        let displayLocalY = clampedY * (info.displayHeightInPoints / info.screenshotHeightInPixels)
        let appKitY = info.displayHeightInPoints - displayLocalY

        return CGPoint(
            x: displayLocalX + info.displayFrame.origin.x,
            y: appKitY + info.displayFrame.origin.y
        )
    }

    /// Screenshot pixel coords → CGEvent global coords (top-left origin of
    /// the primary display) — the space CGEvent.post uses.
    static func cgPoint(x: CGFloat, y: CGFloat, screenNumber: Int?, screens: [CompanionScreenInfo]) -> CGPoint? {
        guard let info = pickScreen(screenNumber, screens: screens),
              let appKit = appKitPoint(x: x, y: y, info: info) else { return nil }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? info.displayFrame.height
        return CGPoint(x: appKit.x, y: primaryHeight - appKit.y)
    }

    /// Screenshot pixel coords → local point (top-left origin) for a
    /// full-screen SwiftUI overlay covering that screen's frame.
    static func overlayLocalPoint(x: CGFloat, y: CGFloat, info: CompanionScreenInfo) -> CGPoint? {
        guard info.screenshotWidthInPixels > 0, info.screenshotHeightInPixels > 0 else { return nil }
        let clampedX = max(0, min(x, info.screenshotWidthInPixels))
        let clampedY = max(0, min(y, info.screenshotHeightInPixels))
        return CGPoint(
            x: clampedX * (info.displayWidthInPoints / info.screenshotWidthInPixels),
            y: clampedY * (info.displayHeightInPoints / info.screenshotHeightInPixels)
        )
    }

    /// Adapts the capture pipeline's structs into the parser's screen infos.
    static func makeScreenInfos(from captures: [(screenshotWidthInPixels: Int, screenshotHeightInPixels: Int, displayWidthInPoints: Int, displayHeightInPoints: Int, displayFrame: CGRect, isCursorScreen: Bool)]) -> [CompanionScreenInfo] {
        captures.map {
            CompanionScreenInfo(
                screenshotWidthInPixels: CGFloat($0.screenshotWidthInPixels),
                screenshotHeightInPixels: CGFloat($0.screenshotHeightInPixels),
                displayWidthInPoints: CGFloat($0.displayWidthInPoints),
                displayHeightInPoints: CGFloat($0.displayHeightInPoints),
                displayFrame: $0.displayFrame,
                isCursorScreen: $0.isCursorScreen
            )
        }
    }
}
