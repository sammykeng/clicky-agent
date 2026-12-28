//
//  CompanionActionExecutor.swift
//  leanring-buddy
//
//  Executes the automation actions parsed by CompanionAutomation:
//  CGEvent-synthesized mouse moves / clicks / drags / scrolling / typing /
//  key combos, timed waits, NSWorkspace app + URL launching, and screen
//  drawing via CompanionDrawOverlayManager.
//
//  Every pointer action glides: the cursor is animated to its target with
//  ease-in-out spacing (see glideCursor) instead of teleporting, and
//  [DRAG:...] holds the button through the whole glide path.
//
//  Permission model: posting CGEvents and opening apps only requires the
//  Accessibility permission Clicky already holds for its global push-to-talk
//  tap — no new TCC prompts.
//

import AppKit
import CoreGraphics
import SwiftUI

// MARK: - Executor

@MainActor
final class CompanionActionExecutor {
    let drawOverlayManager = CompanionDrawOverlayManager()

    /// Raw coordinate clicks within this many display points of a ui element's
    /// center snap to that element's exact center — vision-estimated
    /// coordinates are ±tens of px, AX frames are pixel-exact.
    static let snapRadiusPoints: CGFloat = 24

    /// UI element inventory for [ELCLICK] + click snapping (empty = legacy
    /// behavior: raw coordinates only).
    var uiElements: [ScreenUIElement] = []

    /// Runs the action list sequentially. Point actions are skipped here —
    /// CompanionManager handles those (buddy flight). Returns one log line
    /// per attempted action.
    @discardableResult
    func execute(_ actions: [CompanionAutomationAction], screens: [CompanionScreenInfo], elements: [ScreenUIElement] = []) async -> [String] {
        var log: [String] = []
        uiElements = elements

        for action in actions {
            guard !Task.isCancelled else { break }
            let line = await perform(action, screens: screens)
            log.append(line)
        }
        uiElements = []
        return log
    }

    private func perform(_ action: CompanionAutomationAction, screens: [CompanionScreenInfo]) async -> String {
        switch action {
        case .point:
            return "point: handled by companion (buddy flight)"

        case .elementPoint:
            return "elpoint: handled by companion (buddy flight)"

        case .guide(let status):
            return "guide: \(status) (no-op)"

        case .move(let x, let y, let screenNumber):
            guard let cg = CompanionAutomation.cgPoint(x: CGFloat(x), y: CGFloat(y), screenNumber: screenNumber, screens: screens) else {
                return "move: no screen for coordinates"
            }
            await glideCursor(to: cg)
            return "move: → (\(cg.x), \(cg.y))"

        case .click(let x, let y, let kind, let screenNumber):
            guard let cg = CompanionAutomation.cgPoint(x: CGFloat(x), y: CGFloat(y), screenNumber: screenNumber, screens: screens) else {
                return "click: no screen for coordinates"
            }
            // Accuracy: snap to the nearest ui element center within radius —
            // the model's coordinates are estimates, AX frames are exact.
            let target: CGPoint
            let note: String
            if let snap = snapToElement(near: cg) {
                // Same hit-test guard as elclick: the snapped inventory
                // element's window may be buried under another app's window
                // by now — the click would hit whatever is stacked on top.
                if let targetPid = snap.element.ax?.pid,
                   let hitPid = await ScreenInspector.hitTestPid(at: snap.center), hitPid != targetPid {
                    let hitApp = NSRunningApplication(processIdentifier: hitPid)?.localizedName ?? "pid \(hitPid)"
                    return "click: snapped target '\(elementName(snap.element))' is behind another window (\(hitApp) is on top) — skipped"
                }
                target = snap.center
                note = String(format: " → snapped to el#%d %@ (was %.0fpt off)", snap.element.index, elementName(snap.element), snap.offset)
                drawElementHighlight(snap.element, ttl: 2.0, screens: screens)
            } else {
                target = cg
                note = ""
            }
            await glideCursor(to: target)
            performClick(at: target, kind: kind)
            return "click: \(kind.rawValue) at (\(Int(target.x)), \(Int(target.y)))\(note)"

        case .elementClick(let index, let kind):
            guard index >= 1, index <= uiElements.count else {
                return "elclick: #\(index) out of range (inventory has \(uiElements.count) element(s))"
            }
            // Reveal first (auto scroll-into-view for off-screen / clipped
            // targets), THEN re-read the frame from AX right before the
            // click. Refreshing before scrolling would click the stale frame.
            let revealOutcome = await ScreenElementRevealer.reveal(uiElements[index - 1])
            // Safety: when the reveal failed the fresh frame still points
            // BELOW the window — clicking it would hit whatever app/window
            // happens to sit under that dead coordinate. Skip instead and
            // let the model scroll manually ([SCROLL]) then retry.
            guard revealOutcome.inView, let fresh = revealOutcome.element.ax?.freshFrame() else {
                return "elclick: #\(index) \(elementName(uiElements[index - 1])) could not be scrolled into view — skipped (use [SCROLL] first, then retry)"
            }
            let element = ScreenUIElement(
                index: revealOutcome.element.index, role: revealOutcome.element.role, label: revealOutcome.element.label,
                value: revealOutcome.element.value, cgRect: fresh, screenshotRect: revealOutcome.element.offscreen ? nil : revealOutcome.element.screenshotRect,
                screenNumber: revealOutcome.element.screenNumber, ax: revealOutcome.element.ax,
                offscreen: revealOutcome.element.offscreen, revealHint: revealOutcome.element.revealHint)
            // AX frames are already in the global top-left-origin space
            // CGEvent.post uses — click the exact center, no rescaling.
            let center = CGPoint(x: element.cgRect.midX, y: element.cgRect.midY)
            // Hit-test guard: whatever UI actually sits under the click point
            // must belong to the same app as the target element. When another
            // app's window is stacked on top (the element was revealed inside
            // its own window but that window is buried), the click would land
            // on THAT app — skip and let the model bring the right one forward.
            if let targetPid = element.ax?.pid,
               let hitPid = await ScreenInspector.hitTestPid(at: center), hitPid != targetPid {
                let targetApp = NSRunningApplication(processIdentifier: targetPid)?.localizedName ?? "pid \(targetPid)"
                let hitApp = NSRunningApplication(processIdentifier: hitPid)?.localizedName ?? "pid \(hitPid)"
                return "elclick: #\(index) \(elementName(uiElements[index - 1])) is behind another window (\(hitApp) is on top) — skipped (use [OPEN:\(targetApp)] first, then retry)"
            }
            if !revealOutcome.revealed {
                drawElementHighlight(element, ttl: 2.0, screens: screens)
            }
            await glideCursor(to: center)
            performClick(at: center, kind: kind)
            let revealNote = revealOutcome.revealed ? " (auto-scrolled into view)" : ""
            return "elclick: \(kind.rawValue) #\(index) \(elementName(element)) at (\(Int(center.x)), \(Int(center.y))) — exact center\(revealNote)"

        case .verify(let status):
            // No-op for the executor — the verification loop in
            // CompanionManager consumes this verdict.
            return "verify: \(status) (no-op)"

        case .typeText(let text):
            let ok = typeText(text)
            return ok ? "type: \(text.prefix(40))" : "type: failed (no accessibility trust?)"

        case .keyCombo(let combo):
            let ok = pressKeyCombo(combo)
            return ok ? "key: \(combo)" : "key: unknown key in '\(combo)'"

        case .scroll(let x, let y, let direction, let amount, let screenNumber):
            let cg: CGPoint?
            var shouldGlide = true
            if x < 0 && y < 0 {
                // Short form: scroll at the current cursor position — no glide.
                shouldGlide = false
                cg = currentCGCursorPosition()
            } else {
                cg = CompanionAutomation.cgPoint(x: CGFloat(x), y: CGFloat(y), screenNumber: screenNumber, screens: screens)
            }
            guard let cg else {
                return "scroll: no screen for coordinates"
            }
            if shouldGlide {
                await glideCursor(to: cg)
            }
            performScroll(at: cg, direction: direction, amount: amount)
            return "scroll: \(direction) \(amount) at (\(cg.x), \(cg.y))"

        case .wait(let ms):
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            return "wait: \(ms)ms"

        case .drag(let x1, let y1, let x2, let y2, let durationMs, let screenNumber):
            guard let start = CompanionAutomation.cgPoint(x: CGFloat(x1), y: CGFloat(y1), screenNumber: screenNumber, screens: screens),
                  let end = CompanionAutomation.cgPoint(x: CGFloat(x2), y: CGFloat(y2), screenNumber: screenNumber, screens: screens) else {
                return "drag: no screen for coordinates"
            }
            await performDrag(from: start, to: end, durationMs: durationMs)
            return "drag: (\(start.x), \(start.y)) → (\(end.x), \(end.y)) over \(durationMs)ms"

        case .openApp(let name):
            let ok = await launchApp(named: name)
            return ok ? "open app: \(name)" : "open app: '\(name)' not found"

        case .openURL(let raw):
            let ok = await openURLString(raw)
            return ok ? "url: \(raw)" : "url: invalid '\(raw)'"

        case .draw(let spec):
            drawOverlayManager.show(spec: spec, screens: screens)
            return "draw: \(spec.elements.count) element(s), ttl \(Int(spec.ttl))s"
        }
    }

    // MARK: Element snapping (accuracy boost)

    private struct ElementSnap {
        let element: ScreenUIElement
        let center: CGPoint
        let offset: CGFloat
    }

    /// Nearest ui element whose center lies within snapRadiusPoints of
    /// `point` — vision-estimated coordinates are ±tens of px, AX frames
    /// are pixel-exact, so raw clicks get pulled onto real controls.
    private func snapToElement(near point: CGPoint) -> ElementSnap? {
        guard !uiElements.isEmpty else { return nil }
        var best: ElementSnap?
        var bestDistance = Self.snapRadiusPoints
        for element in uiElements {
            // Off-screen elements carry stale frames (scrolled out of their
            // window) — snapping a raw click onto one would miss. Only
            // visible elements are snap targets.
            guard !element.offscreen else { continue }
            let rect = element.cgRect
            guard rect.width > 0, rect.height > 0 else { continue }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let distance = hypot(center.x - point.x, center.y - point.y)
            if distance < bestDistance {
                bestDistance = distance
                best = ElementSnap(element: element, center: center, offset: distance)
            }
        }
        return best
    }

    /// Short human-readable name for logs: label if present, else the AX
    /// role without the "AX" prefix ("AXButton" → "Button").
    private func elementName(_ element: ScreenUIElement) -> String {
        let label = element.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty {
            return label.count > 40 ? String(label.prefix(40)) + "…" : label
        }
        let role = element.role.hasPrefix("AX") ? String(element.role.dropFirst(2)) : element.role
        return role.isEmpty ? "element" : role
    }

    /// Flashes a 2s rectangle around the element being clicked so the user
    /// sees exactly what got hit. Uses the element's screenshot-space frame
    /// (the overlay pipeline's coordinate system), not the CGEvent frame.
    private func drawElementHighlight(_ element: ScreenUIElement, ttl: TimeInterval, screens: [CompanionScreenInfo]) {
        guard let rect = element.screenshotRect else { return }
        let spec = CompanionDrawSpec(
            elements: [
                CompanionDrawElement(
                    points: [[rect.minX, rect.minY], [rect.maxX, rect.maxY]],
                    shape: .rect,
                    colorHex: "#f59e0b",
                    width: 3,
                    text: nil,
                    fontSize: 14
                )
            ],
            ttl: ttl,
            screenNumber: element.screenNumber
        )
        drawOverlayManager.show(spec: spec, screens: screens)
    }

    // MARK: Mouse

    private func postMouseEvent(_ type: CGEventType, at position: CGPoint, clickState: Int = 1, button: CGMouseButton = .left) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.post(tap: .cghidEventTap)
    }

    private func performClick(at position: CGPoint, kind: CompanionClickKind) {
        // Always move first so the system shows the cursor transition.
        postMouseEvent(.mouseMoved, at: position)
        usleep(25_000)

        switch kind {
        case .left:
            postMouseEvent(.leftMouseDown, at: position)
            usleep(15_000)
            postMouseEvent(.leftMouseUp, at: position)
        case .double:
            // First full click, then a second with clickState = 2.
            postMouseEvent(.leftMouseDown, at: position)
            usleep(15_000)
            postMouseEvent(.leftMouseUp, at: position)
            usleep(25_000)
            postMouseEvent(.leftMouseDown, at: position, clickState: 2)
            usleep(15_000)
            postMouseEvent(.leftMouseUp, at: position, clickState: 2)
        case .right:
            postMouseEvent(.rightMouseDown, at: position, button: .right)
            usleep(15_000)
            postMouseEvent(.rightMouseUp, at: position, button: .right)
        }
    }

    private func performScroll(at position: CGPoint, direction: String, amount: Int) {
        postMouseEvent(.mouseMoved, at: position)
        usleep(25_000)

        let vertical = ["up", "down"].contains(direction)
        let signed = (direction == "up" || direction == "left") ? Int32(amount) : -Int32(amount)
        let wheelCount = vertical ? 1 : 2
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: UInt32(wheelCount),
            wheel1: vertical ? signed : 0,
            wheel2: vertical ? 0 : signed,
            wheel3: 0
        ) else { return }
        event.post(tap: .cghidEventTap)
    }

    // MARK: Smooth cursor glide

    /// Animates the cursor to `target` with ease-in-out spacing so pointer
    /// motion reads as a human glide instead of a teleport. Each step posts a
    /// .mouseMoved CGEvent and yields with Task.sleep, so the main actor (UI)
    /// stays free while the pointer travels.
    private func glideCursor(to target: CGPoint, durationMs: Int = 0) async {
        let start = currentCGCursorPosition()
        let distance = hypot(target.x - start.x, target.y - start.y)
        guard distance > 8 else {
            postMouseEvent(.mouseMoved, at: target)
            return
        }

        let total = durationMs > 0 ? durationMs : glideDuration(for: distance)
        let steps = max(10, min(64, Int(distance / 10)))
        let delayNs = UInt64(max(4_000_000, total * 1_000_000 / steps))

        for step in 1...steps {
            guard !Task.isCancelled else { return }
            let t = CGFloat(step) / CGFloat(steps)
            let eased = 0.5 - 0.5 * cos(t * .pi)
            let point = CGPoint(
                x: start.x + (target.x - start.x) * eased,
                y: start.y + (target.y - start.y) * eased
            )
            postMouseEvent(.mouseMoved, at: point)
            try? await Task.sleep(nanoseconds: delayNs)
        }
        postMouseEvent(.mouseMoved, at: target)
    }

    /// 160ms for short hops up to ~420ms for full-screen crossings.
    private func glideDuration(for distance: CGFloat) -> Int {
        Int(max(160, min(420, 160 + distance / 4)))
    }

    /// Current cursor position in CG (top-left origin) coordinates.
    private func currentCGCursorPosition() -> CGPoint {
        let mouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? mouse.y
        return CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
    }

    /// Press at `start`, glide the held button to `end`, release — the smooth
    /// primitive behind [DRAG:...]. Eased spacing keeps drag momentum natural
    /// (sliders, window moves, text selection all behave like a real hand).
    private func performDrag(from start: CGPoint, to end: CGPoint, durationMs: Int) async {
        await glideCursor(to: start)
        postMouseEvent(.mouseMoved, at: start)
        postMouseEvent(.leftMouseDown, at: start)
        try? await Task.sleep(nanoseconds: 120_000_000) // let the app register the press

        let steps = max(12, min(80, durationMs / 12))
        let delayNs = UInt64(max(4_000_000, durationMs * 1_000_000 / steps))
        for step in 1...steps {
            guard !Task.isCancelled else { break }
            let t = CGFloat(step) / CGFloat(steps)
            let eased = 0.5 - 0.5 * cos(t * .pi)
            let point = CGPoint(
                x: start.x + (end.x - start.x) * eased,
                y: start.y + (end.y - start.y) * eased
            )
            postMouseEvent(.leftMouseDragged, at: point)
            try? await Task.sleep(nanoseconds: delayNs)
        }
        postMouseEvent(.leftMouseDragged, at: end)
        try? await Task.sleep(nanoseconds: 80_000_000)
        postMouseEvent(.leftMouseUp, at: end)
    }

    // MARK: Keyboard

    private func postKeyEvent(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags = []) -> Bool {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown) else { return false }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        return true
    }

    private func typeText(_ text: String) -> Bool {
        for character in text {
            if character == "\n" {
                guard postKeyEvent(keyCode: 36, keyDown: true), postKeyEvent(keyCode: 36, keyDown: false) else { return false }
            } else {
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { return false }
                let utf16 = Array(character.utf16.prefix(1))
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                down.post(tap: .cghidEventTap)
                guard let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return false }
                up.post(tap: .cghidEventTap)
            }
            usleep(4_000)
        }
        return true
    }

    /// Presses a combo like "cmd+shift+t", "ctrl+a", "return", "f5".
    private func pressKeyCombo(_ combo: String) -> Bool {
        var flags: CGEventFlags = []
        var mainKey: String?

        for token in combo.components(separatedBy: "+") {
            let part = token.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { return false }
            switch part {
            case "cmd", "command": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            case "fn", "function": flags.insert(.maskSecondaryFn)
            default:
                if mainKey == nil { mainKey = part } else { return false }
            }
        }

        guard let mainKey else { return false }
        guard let keyCode = Self.keyCodes[mainKey] else { return false }

        // Modifier-only combos still need a main key; LLM is told to include one.
        return postKeyEvent(keyCode: keyCode, keyDown: true, flags: flags)
            && postKeyEvent(keyCode: keyCode, keyDown: false, flags: flags)
    }

    /// Carbon virtual keycodes for the ANSI layout.
    private static let keyCodes: [String: CGKeyCode] = {
        let letters: [(String, CGKeyCode)] = [
            ("a", 0x00), ("s", 0x01), ("d", 0x02), ("f", 0x03), ("h", 0x04), ("g", 0x05),
            ("z", 0x06), ("x", 0x07), ("c", 0x08), ("v", 0x09), ("b", 0x0B), ("q", 0x0C),
            ("w", 0x0D), ("e", 0x0E), ("r", 0x0F), ("y", 0x10), ("t", 0x11), ("o", 0x1F),
            ("u", 0x20), ("i", 0x22), ("p", 0x23), ("l", 0x25), ("j", 0x26), ("k", 0x28),
            ("n", 0x2D), ("m", 0x2E),
        ]
        let digits: [(String, CGKeyCode)] = [
            ("0", 29), ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23),
            ("6", 22), ("7", 26), ("8", 28), ("9", 25),
        ]
        let specials: [(String, CGKeyCode)] = [
            ("space", 49), ("return", 36), ("enter", 36), ("tab", 48), ("esc", 53),
            ("escape", 53), ("delete", 51), ("backspace", 51), ("forwarddelete", 117),
            ("up", 126), ("down", 125), ("left", 123), ("right", 124),
            ("home", 115), ("end", 119), ("pageup", 116), ("pagedown", 121),
            ("f1", 122), ("f2", 120), ("f3", 99), ("f4", 118), ("f5", 96), ("f6", 97),
            ("f7", 98), ("f8", 100), ("f9", 101), ("f10", 109), ("f11", 103), ("f12", 111),
            ("minus", 27), ("equal", 24), ("comma", 43), ("period", 47), ("slash", 44),
            ("semicolon", 41), ("quote", 39), ("backquote", 50), ("bracketleft", 33),
            ("bracketright", 30), ("backslash", 42), ("plus", 24), ("capslock", 57),
        ]
        var map: [String: CGKeyCode] = [:]
        for (name, code) in letters + digits + specials { map[name] = CGKeyCode(code) }
        return map
    }()

    // MARK: Launching

    private func launchApp(named name: String) async -> Bool {
        // `open -a` resolves by exact name, then fuzzy matches installed apps.
        let ok = await runProcess("/usr/bin/open", arguments: ["-a", name])
        if ok { return true }
        // Fallback: NSWorkspace (also activates an already-running app).
        return NSWorkspace.shared.launchApplication(name)
    }

    private func openURLString(_ raw: String) async -> Bool {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.contains("://") {
            candidate = candidate.hasPrefix("mailto:") ? candidate : "https://\(candidate)"
        }
        guard let url = URL(string: candidate) else { return false }
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: { _, error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private nonisolated func runProcess(_ path: String, arguments: [String]) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { task in
                continuation.resume(returning: task.terminationStatus == 0)
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: false)
            }
        }
    }
}

// MARK: - Draw overlay

@MainActor
final class CompanionDrawOverlayManager {
    private struct ActiveDrawing {
        let window: NSWindow
        let dismissTask: Task<Void, Never>
    }

    /// Active drawing passes. The LLM [DRAW] path shows one at a time (a new
    /// show() replaces the previous one); the debug element-boxes pass shows
    /// one overlay per screen simultaneously via replacesPrevious: false.
    private var activeDrawings: [ActiveDrawing] = []

    func show(spec: CompanionDrawSpec, screens: [CompanionScreenInfo], replacesPrevious: Bool = true) {
        if replacesPrevious {
            dismiss()
        }

        guard let info = CompanionAutomation.pickScreen(spec.screenNumber, screens: screens),
              let screen = matchingScreen(for: info) else { return }

        // Convert screenshot-space elements into window-local SwiftUI points.
        // Reuses CompanionDrawOverlayView.LocalElement so the view type matches.
        var localElements: [CompanionDrawOverlayView.LocalElement] = []
        for element in spec.elements {
            let converted: [CGPoint?] = element.points.map { pair in
                guard pair.count >= 2 else { return nil }
                return CompanionAutomation.overlayLocalPoint(x: pair[0], y: pair[1], info: info)
            }
            guard converted.allSatisfy({ $0 != nil }) else { continue }
            localElements.append(
                CompanionDrawOverlayView.LocalElement(element: element, localPoints: converted.map { $0! })
            )
        }
        guard !localElements.isEmpty else { return }

        let frame = info.displayFrame
        let window = DrawOverlayWindow(contentRect: frame)
        let ttl = spec.ttl

        let dismissTask = Task { [weak self, weak window] in
            try? await Task.sleep(nanoseconds: UInt64(ttl * 1_000_000_000))
            await MainActor.run {
                guard let window, window.isVisible else { return }
                window.alphaValue = 0  // Canvas view already faded; close hard.
                self?.removeDrawing(window: window)
            }
        }
        activeDrawings.append(ActiveDrawing(window: window, dismissTask: dismissTask))

        let view = CompanionDrawOverlayView(elements: localElements, ttl: ttl) { [weak self] in
            self?.dismiss()
        }
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        for drawing in activeDrawings {
            drawing.dismissTask.cancel()
            drawing.window.orderOut(nil)
        }
        activeDrawings = []
    }

    private func removeDrawing(window: NSWindow) {
        activeDrawings.removeAll { $0.window === window }
    }

    private func matchingScreen(for info: CompanionScreenInfo) -> NSScreen? {
        NSScreen.screens.first { abs($0.frame.minX - info.displayFrame.minX) < 1 && abs($0.frame.minY - info.displayFrame.minY) < 1 }
            ?? NSScreen.screens.first { $0.frame.size == info.displayFrame.size }
    }
}

/// Borderless, click-through, transparent overlay window for drawings.
/// Mirrors OverlayWindow but sits at .screenSaver level and ignores all input.
private final class DrawOverlayWindow: NSWindow {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        level = .screenSaver
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hasShadow = false
    }
}

/// Fades in, draws for `ttl` seconds, fades out, then calls onFinished.
struct CompanionDrawOverlayView: View {
    struct LocalElement {
        let element: CompanionDrawElement
        let localPoints: [CGPoint]
    }

    let elements: [LocalElement]
    let ttl: TimeInterval
    let onFinished: () -> Void

    @State private var opacity: Double = 0

    var body: some View {
        Canvas { context, _ in
            for item in elements {
                draw(item, into: &context)
            }
        }
        .allowsHitTesting(false)
        .opacity(opacity)
        .task {
            withAnimation(.easeIn(duration: 0.15)) { opacity = 1 }
            try? await Task.sleep(nanoseconds: UInt64(ttl * 1_000_000_000))
            withAnimation(.easeOut(duration: 0.6)) { opacity = 0 }
            try? await Task.sleep(nanoseconds: 700_000_000)
            onFinished()
        }
    }

    private func color(for element: CompanionDrawElement) -> Color {
        Color(hex: element.colorHex)
    }

    private func draw(_ item: LocalElement, into context: inout GraphicsContext) {
        let element = item.element
        let strokeColor = color(for: element)
        let width = element.width

        switch element.shape {
        case .line, .arrow:
            guard let start = item.localPoints.first, let end = item.localPoints.last else { return }
            var path = Path()
            path.move(to: start)
            path.addLine(to: end)
            context.stroke(path, with: .color(strokeColor), style: StrokeStyle(lineWidth: width, lineCap: .round))

            if element.shape == .arrow {
                // Arrowhead: two short lines at ±25° from the end.
                let angle = atan2(end.y - start.y, end.x - start.x)
                let headLength = max(14, width * 4)
                for offset in [CGFloat.pi * 0.14, -CGFloat.pi * 0.14] {
                    let headEnd = CGPoint(
                        x: end.x - headLength * cos(angle + offset),
                        y: end.y - headLength * sin(angle + offset)
                    )
                    var head = Path()
                    head.move(to: end)
                    head.addLine(to: headEnd)
                    context.stroke(head, with: .color(strokeColor), style: StrokeStyle(lineWidth: width, lineCap: .round))
                }
            }

        case .circle, .ellipse, .rect, .highlight:
            guard item.localPoints.count >= 2 else { return }
            let topLeft = item.localPoints[0]
            let bottomRight = item.localPoints[1]
            let rect = CGRect(
                x: min(topLeft.x, bottomRight.x),
                y: min(topLeft.y, bottomRight.y),
                width: abs(bottomRight.x - topLeft.x),
                height: abs(bottomRight.y - topLeft.y)
            )
            if element.shape == .rect || element.shape == .highlight {
                let path = Path(rect)
                if element.shape == .highlight {
                    context.fill(path, with: .color(strokeColor.opacity(0.18)))
                }
                context.stroke(path, with: .color(strokeColor.opacity(element.shape == .highlight ? 1 : 1)), style: StrokeStyle(lineWidth: width, lineCap: .round))
            } else {
                let path = Path(ellipseIn: rect)
                context.stroke(path, with: .color(strokeColor), style: StrokeStyle(lineWidth: width, lineCap: .round))
            }

        case .path:
            guard item.localPoints.count >= 2 else { return }
            var path = Path()
            path.move(to: item.localPoints[0])
            for point in item.localPoints.dropFirst() {
                path.addLine(to: point)
            }
            context.stroke(path, with: .color(strokeColor), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))

        case .text:
            guard let text = element.text, let anchor = item.localPoints.first else { return }
            let fontSize = element.fontSize
            let boxWidth = max(CGFloat(text.count) * fontSize * 0.58 + 16, 40)
            let boxHeight = fontSize * 1.7
            let box = CGRect(x: anchor.x, y: anchor.y, width: boxWidth, height: boxHeight)
            let background = Path(roundedRect: box, cornerRadius: 8)
            context.fill(background, with: .color(.black.opacity(0.55)))
            context.stroke(background, with: .color(strokeColor), lineWidth: 1.5)
            context.draw(
                Text(text)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundColor(.white),
                at: CGPoint(x: anchor.x + boxWidth / 2, y: anchor.y + boxHeight / 2)
            )
        }
    }
}

