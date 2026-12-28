//
//  ScreenInspector.swift
//  leanring-buddy
//
//  Accessibility-based UI element inventory for the companion automation
//  pipeline. Walks the AX tree of every visible regular app, collects
//  actionable elements (buttons, links, text fields, menu items, …) with
//  their EXACT pixel frames, and serializes a compact prompt block so the
//  LLM can target elements by index via [ELCLICK:index] instead of guessing
//  coordinates from the screenshot.
//
//  Why AX and not vision: a vision model estimates box coordinates with a
//  ±tens-of-pixels error (the source of "clicks near but miss"); AX frames
//  are pixel-exact because they come from the window server itself.
//
//  Coordinate spaces:
//  - AX position/size arrive in global top-left-origin coordinates — the
//    same space CGEvent.post uses, so clicking an element center is direct.
//  - For the prompt and the draw overlay we also convert each frame into
//    that screen's screenshot pixel space (top-left origin of the image),
//    matching the [POINT]/[CLICK] coordinate space Claude already uses.
//
//  Permission: reuses the Accessibility TCC grant Clicky already holds for
//  push-to-talk + CGEvents (stable across builds via the ClickyDev signing
//  identity). If trust is missing, inspect() returns [] and the pipeline
//  behaves exactly as before (pure screenshot + coordinates).
//

import AppKit
import ApplicationServices

// MARK: - Element model

/// Sendable box around a live AXUIElement reference so an element can be
/// re-read (fresh frame) or scrolled into view AFTER the walk finished.
/// AXUIElement CF objects are thread-safe for attribute reads, and every
/// use goes through ScreenElementRevealer on a detached task.
final class AXElementRef: @unchecked Sendable {
    let raw: AXUIElement
    init(_ raw: AXUIElement) { self.raw = raw }

    /// pid of the app that owns this element — the click hit-test guard
    /// compares it with whatever UI actually sits under the click point.
    var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(raw, &p)
        return p
    }

    /// Re-reads the element's frame from AX RIGHT NOW — catches the
    /// stale-frame drift Chrome produces between the inventory pass and the
    /// moment the action actually runs.
    func freshFrame() -> CGRect? { ScreenInspector.axFrame(of: raw) }
}

/// One clickable/meaningful UI element found on screen. Sendable so it can
/// cross from the detached AX-walk task back to the @MainActor pipeline.
struct ScreenUIElement: Sendable {
    /// 1-based, stable within one inspection pass (what [ELCLICK:n] refers to).
    let index: Int
    /// AX role, e.g. "AXButton", "AXTextField", "AXLink".
    let role: String
    /// Best human-readable label (title → description → value → help).
    let label: String
    /// Current value for text-like roles (truncated).
    let value: String
    /// Frame in global top-left-origin coordinates (CGEvent space).
    /// NOTE: can be stale for scrolled web content — always re-read via
    /// ScreenElementRevealer before pointing/clicking.
    let cgRect: CGRect
    /// Frame in the target screen's screenshot pixel space, or nil when the
    /// element sits off every captured screen.
    let screenshotRect: CGRect?
    /// 1-based screen number (Claude's image-label numbering), or nil.
    let screenNumber: Int?
    /// Live AX reference for scroll-into-view + fresh-frame reads. nil for
    /// elements that dropped their AX handle.
    let ax: AXElementRef?
    /// True when the element exists but sits OUTSIDE the visible viewport
    /// (scrolled out of its window). Listed in the prompt's off-screen
    /// section so the model can target it and let the app reveal it.
    let offscreen: Bool
    /// "below" | "above" — where the off-screen element sits relative to
    /// its window (used in the prompt and reveal direction).
    let revealHint: String?

    init(index: Int, role: String, label: String, value: String,
         cgRect: CGRect, screenshotRect: CGRect?, screenNumber: Int?,
         ax: AXElementRef? = nil, offscreen: Bool = false, revealHint: String? = nil) {
        self.index = index
        self.role = role
        self.label = label
        self.value = value
        self.cgRect = cgRect
        self.screenshotRect = screenshotRect
        self.screenNumber = screenNumber
        self.ax = ax
        self.offscreen = offscreen
        self.revealHint = revealHint
    }
}

enum ScreenInspector {

    // MARK: Public API

    /// Walks every visible regular app and returns the element inventory.
    /// Runs the AX walk off the main actor (AX calls are synchronous and can
    /// take 50–300 ms). Never throws — failures degrade to an empty list.
    static func inspectAll(screens: [CompanionScreenInfo]) async -> [ScreenUIElement] {
        let capture = await Task.detached(priority: .userInitiated) { () -> [RawElement] in
            walkAllApps()
        }.value

        guard !capture.isEmpty else { return [] }
        return await MainActor.run {
            numberAndMap(raw: capture, screens: screens)
        }
    }

    /// Compact prompt block describing the inventory, or "" when empty.
    /// Coordinates are in each image's pixel space — the same space as
    /// [POINT]/[CLICK].
    static func promptBlock(for elements: [ScreenUIElement]) -> String {
        guard !elements.isEmpty else { return "" }

        var lines: [String] = [
            "ui elements on screen (exact clickable regions, x,y = pixel coords in that image, w×h = size).",
            "to click one of these, use [ELCLICK:index] — it always lands dead center. prefer it over [CLICK:x,y] whenever the element is listed here.",
            "to POINT the buddy at one of these (guided teaching, no click), use [ELPOINT:index] — exact center, never misses. prefer it over [POINT:x,y] whenever the element is listed here:",
        ]

        var currentScreen: Int?
        for element in elements where !element.offscreen {
            if element.screenNumber != currentScreen {
                currentScreen = element.screenNumber
                lines.append("— screen\(currentScreen ?? 1) —")
            }
            guard let rect = element.screenshotRect else { continue }
            var line = "#\(element.index) \(roleName(element.role)) \(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))×\(Int(rect.height))"
            if !element.label.isEmpty {
                line += " \"\(element.label)\""
            }
            if !element.value.isEmpty {
                line += " [value: \(element.value)]"
            }
            lines.append(line)
        }

        // Off-screen section: elements that exist but sit outside the visible
        // viewport (typically Chrome's whole-DOM expose of a scrolled page).
        // The model can target them directly — the app auto-scrolls them into
        // view and re-reads their real position before pointing/clicking.
        let offscreen = elements.filter { $0.offscreen }
        if !offscreen.isEmpty {
            lines.append("")
            lines.append("off-screen elements (exist but currently OUTSIDE the visible area — listed by name only):")
            lines.append("[ELPOINT:index] / [ELCLICK:index] on an off-screen row AUTO-SCROLLS it into view first, then aims/clicks at the real position — never use [POINT] pixel coords for these, and no manual [SCROLL] needed.")
            for element in offscreen {
                var line = "#\(element.index) \(roleName(element.role))"
                if let hint = element.revealHint {
                    line += " [off-screen, \(hint) the window]"
                }
                if !element.label.isEmpty {
                    line += " \"\(element.label)\""
                }
                if !element.value.isEmpty {
                    line += " [value: \(element.value)]"
                }
                lines.append(line)
            }
        }

        lines.append("if the thing you need is in NEITHER list, [SCROLL] to reveal it, then aim in your next response.")
        lines.append("windows buried behind other windows are NOT listed — if the app you need has no elements here, [OPEN:app name] to bring it to the front, then act in your next response.")
        return lines.joined(separator: "\n")
    }

    // MARK: Raw walk (runs off-main)

    /// Intermediate frame straight from AX — global top-left-origin coords.
    private struct RawElement: Sendable {
        let role: String
        let label: String
        let value: String
        let cgRect: CGRect
        let ax: AXElementRef?
        let offscreen: Bool
        /// "below" | "above" — relative to the containing window.
        let revealHint: String?

        init(role: String, label: String, value: String, cgRect: CGRect,
             ax: AXElementRef? = nil, offscreen: Bool = false, revealHint: String? = nil) {
            self.role = role
            self.label = label
            self.value = value
            self.cgRect = cgRect
            self.ax = ax
            self.offscreen = offscreen
            self.revealHint = revealHint
        }
    }

    private static let keepRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXMenuButton", "AXMenuItem", "AXLink", "AXTextField", "AXTextArea",
        "AXSearchField", "AXComboBox", "AXSlider", "AXTabGroup",
        "AXStaticText", "AXImage", "AXIncrementor", "AXColorWell",
        "AXDatePicker", "AXTokenField", "AXMenuBarItem",
    ]

    private static let textRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
        "AXStaticText", "AXTokenField",
    ]

    /// Hard caps so a pathological app (huge tables) can't stall the pipeline
    /// or blow up the prompt. Nodes = everything visited, kept = emitted.
    private static let maxNodesPerApp = 2500
    private static let maxKeptPerApp = 400
    private static let maxChildrenPerNode = 250
    private static let maxLabelLength = 64
    private static let maxValueLength = 48
    /// Off-screen elements are appended to the inventory (auto-reveal targets)
    /// but capped separately — a scrolled Chrome page can expose hundreds.
    private static let maxOffscreenPerApp = 30

    // MARK: Buried-window culling

    /// One regular (layer-0) window the window server is actually rendering.
    /// CGWindowList reports on-screen windows front to back, which is the
    /// stacking order the AX tree doesn't expose.
    private struct OnScreenWindow: Sendable {
        let pid: pid_t
        let frame: CGRect
    }

    /// Snapshot of on-screen windows, front → back. Layer 0 only (dock,
    /// menu bar, overlays and desktop live on other layers) and nearly
    /// transparent helper windows dropped. Used to detect AX windows that
    /// aren't rendered at all (other Space / minimized) and to measure how
    /// much of a window is covered by windows stacked in front of it.
    private static func onScreenWindows() -> [OnScreenWindow] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        var result: [OnScreenWindow] = []
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha < 0.05 { continue }
            guard let pidInt = info[kCGWindowOwnerPID as String] as? Int,
                  let boundsDict = info[kCGWindowBounds as String],
                  // CF-bridge cast (as? on CF types is a compile error —
                  // unconditional as! never traps); the failable
                  // dictionaryRepresentation init is the real validator.
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as! CFDictionary)
            else { continue }
            result.append(OnScreenWindow(pid: pid_t(pidInt), frame: bounds))
        }
        return result
    }

    /// Fraction of `frame` covered by `front` windows (already known to be
    /// stacked above the owner). Coarse 8×6 point sampling — enough to tell
    /// "fully buried" from "peeking out at the edge".
    private static func occludedRatio(of frame: CGRect, front: [OnScreenWindow]) -> Double {
        guard !front.isEmpty, frame.width > 0, frame.height > 0 else { return 0 }
        let cols = 8, rows = 6
        var covered = 0
        for row in 0..<rows {
            for col in 0..<cols {
                let point = CGPoint(
                    x: frame.minX + frame.width * (CGFloat(col) + 0.5) / CGFloat(cols),
                    y: frame.minY + frame.height * (CGFloat(row) + 0.5) / CGFloat(rows))
                if front.contains(where: { $0.frame.contains(point) }) { covered += 1 }
            }
        }
        return Double(covered) / Double(cols * rows)
    }

    /// True when the AX window is not rendered on screen at all (other
    /// Space, minimized, hidden) or ≥85% covered by windows stacked in
    /// front of it. A window that is even partly exposed stays — split
    /// views and corner overlaps are normal; only near-fully-buried
    /// windows leave the inventory, because their elements sit at
    /// coordinates where ANOTHER window would receive the click.
    private static func isBuried(windowFrame: CGRect, pid: pid_t, onScreen: [OnScreenWindow]) -> Bool {
        var matchIndex: Int?
        for (index, cg) in onScreen.enumerated() where cg.pid == pid {
            let sameOrigin = abs(cg.frame.minX - windowFrame.minX) < 8
                && abs(cg.frame.minY - windowFrame.minY) < 8
                && abs(cg.frame.width - windowFrame.width) < 12
                && abs(cg.frame.height - windowFrame.height) < 12
            if sameOrigin { matchIndex = index; break }
            if matchIndex == nil, cg.frame.intersects(windowFrame) { matchIndex = index }
        }
        guard let matchIndex else { return true }
        return occludedRatio(of: windowFrame, front: Array(onScreen.prefix(matchIndex))) >= 0.85
    }

    private static func walkAllApps() -> [RawElement] {
        guard AXIsProcessTrusted() else { return [] }

        let onScreen = onScreenWindows()
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .sorted { a, b in
                if a.isActive != b.isActive { return a.isActive }
                return (a.localizedName ?? "") < (b.localizedName ?? "")
            }

        var all: [RawElement] = []
        for app in apps.prefix(12) {
            all.append(contentsOf: walkApp(app.processIdentifier, onScreen: onScreen))
            if all.count >= maxKeptPerApp * 6 { break }
        }
        return all
    }

    private static func walkApp(_ pid: pid_t, onScreen: [OnScreenWindow]) -> [RawElement] {
        let appElement = AXUIElementCreateApplication(pid)
        // 1s messaging timeout per attribute call so a hung app can't block
        // the walk forever (default is effectively infinite for remote apps).
        AXUIElementSetMessagingTimeout(appElement, 1.0)

        var windowsRef: CFTypeRef?
        let result = copyValue(appElement, kAXWindowsAttribute, into: &windowsRef)
        guard result == .success, let windows = windowsRef as? [AXUIElement] else { return [] }

        // Only real window containers. Safari in the wild returns the app
        // element itself (role AXApplication) as a "window" here — its subtree
        // is a recursive menu graph, and walking it burned the entire node
        // budget on menu cycles before any real window was reached, so the
        // inventory came back as menu-bar items only and the web content
        // vanished. Fail open on an unreadable role (a real window whose
        // role read failed must not be dropped).
        var candidates = windows.prefix(12).filter { window in
            switch axRole(of: window) {
            case "AXWindow", "AXDialog", "AXSheet", "AXPanel": return true
            case nil: return true
            default: return false
            }
        }
        if candidates.isEmpty {
            // kAXWindows handed back nothing walkable (degraded AX server —
            // seen on Safari). Hunt for real window elements among the app's
            // children before giving up on the app entirely.
            candidates = huntWindows(under: appElement)
        }

        var kept: [RawElement] = []
        var visited = 0
        var offscreenCount = 0
        var seen = Set<UInt>()
        for window in candidates {
            // Viewport culling: web engines (Chrome/Electron) expose their WHOLE
            // DOM through AX — elements scrolled out of view keep stale frames,
            // which used to flood the inventory (and the debug boxes overlay)
            // with hundreds of dead targets the LLM would point at. Visible
            // elements are kept; labeled off-screen ones are still collected
            // (capped) as auto-reveal targets the LLM can name without coords.
            let windowFrame = axFrame(of: window)
            // Skip windows that aren't rendered on screen or are buried
            // under other windows: their elements sit at coordinates where
            // ANOTHER window would receive the click — inventorying them
            // made the LLM aim at controls it could never hit (and flooded
            // the debug element-box overlay with dead targets).
            if let windowFrame, isBuried(windowFrame: windowFrame, pid: pid, onScreen: onScreen) {
                continue
            }
            walk(element: window, depth: 0, kept: &kept, visited: &visited,
                 windowFrame: windowFrame, offscreenCount: &offscreenCount, seen: &seen)
        }
        return kept
    }

    /// kAXRole or nil when the read failed (caller decides whether to fail open).
    private static func axRole(of element: AXUIElement) -> String? {
        var roleRef: CFTypeRef?
        guard copyValue(element, kAXRoleAttribute, into: &roleRef) == .success,
              let role = roleRef as? String else { return nil }
        return role
    }

    /// Budgeted fallback search for real window containers when
    /// kAXWindowsAttribute returns nothing usable. Node- and depth-capped and
    /// never descends into menu subtrees — their parent/child cycles are
    /// exactly what burns node budgets in the first place.
    private static func huntWindows(under root: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var visited = 0
        func hunt(_ element: AXUIElement, depth: Int) {
            guard depth <= 3, visited < 200, found.count < 12 else { return }
            visited += 1
            switch axRole(of: element) {
            case "AXWindow", "AXDialog", "AXSheet", "AXPanel":
                found.append(element)
                return
            case "AXMenu", "AXMenuBar", "AXMenuItem":
                return
            default:
                break
            }
            var childrenRef: CFTypeRef?
            guard copyValue(element, kAXChildrenAttribute, into: &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else { return }
            for child in children.prefix(50) {
                hunt(child, depth: depth + 1)
            }
        }
        hunt(root, depth: 0)
        return found
    }

    private static func walk(
        element: AXUIElement,
        depth: Int,
        kept: inout [RawElement],
        visited: inout Int,
        windowFrame: CGRect?,
        offscreenCount: inout Int,
        seen: inout Set<UInt>
    ) {
        guard depth <= 14, visited < maxNodesPerApp else { return }
        visited += 1

        // Cycle guard: AX parent/child graphs contain loops (a menu item's
        // child list walks back to its parent menu; app elements repeat).
        // Without this one cyclic subtree burns the whole node budget — the
        // walk truncates mid-page and everything below silently vanishes.
        if !seen.insert(CFHash(element)).inserted { return }

        var roleRef: CFTypeRef?
        copyValue(element, kAXRoleAttribute, into: &roleRef)
        let role = roleRef as? String ?? "AXUnknown"

        // Containers: don't emit, but keep walking into children (buttons live
        // inside AXGroup/AXSplitGroup/etc).
        let isContainer = !keepRoles.contains(role)

        if !isContainer {
            if let raw = readElement(element, role: role, windowFrame: windowFrame) {
                if raw.offscreen {
                    if offscreenCount < maxOffscreenPerApp {
                        kept.append(raw)
                        offscreenCount += 1
                    }
                } else {
                    kept.append(raw)
                    if kept.count >= maxKeptPerApp { return }
                }
            }
        }

        var childrenRef: CFTypeRef?
        let result = copyValue(element, kAXChildrenAttribute, into: &childrenRef)
        guard result == .success, let children = childrenRef as? [AXUIElement] else { return }
        // Menu structures are a parent/child cycle trap (see cycle guard).
        // The top-level items themselves stay in the inventory as clickable
        // AXMenuBarItem entries; only the descent stops here.
        if role == "AXMenu" || role == "AXMenuItem" || role == "AXMenuBar" || role == "AXMenuBarItem" {
            return
        }
        for child in children.prefix(maxChildrenPerNode) {
            walk(element: child, depth: depth + 1, kept: &kept, visited: &visited,
                 windowFrame: windowFrame, offscreenCount: &offscreenCount, seen: &seen)
            if kept.count >= maxKeptPerApp { return }
        }
    }

    private static func readElement(
        _ element: AXUIElement,
        role: String,
        windowFrame: CGRect?
    ) -> RawElement? {
        guard let frame = axFrame(of: element) else { return nil }
        // Drop degenerate and obviously-invisible elements.
        guard frame.width >= 4, frame.height >= 4 else { return nil }

        let title = axString(element, kAXTitleAttribute)
        let description = axString(element, kAXDescriptionAttribute)
        var value = ""
        if textRoles.contains(role) {
            value = String(axString(element, kAXValueAttribute).prefix(maxValueLength))
                .replacingOccurrences(of: "\n", with: " ")
        }
        let help = axString(element, kAXHelpAttribute)

        var label = title.isEmpty ? description : title
        if label.isEmpty { label = help }
        if label.isEmpty, role == "AXImage", !value.isEmpty { label = value }
        label = String(label.prefix(maxLabelLength)).trimmingCharacters(in: .whitespacesAndNewlines)

        // An unlabeled button still matters (icon-only toolbar buttons) — keep
        // it with an empty label. Unlabeled static text is noise — drop it.
        if role == "AXStaticText" && label.isEmpty && value.isEmpty { return nil }

        // Viewport classification (see walkApp): intersecting → visible;
        // otherwise → off-screen auto-reveal candidate. Only labeled
        // actionable controls / valued text fields are worth listing —
        // unlabeled off-screen noise stays dropped. Intersection — not
        // containment — keeps partially visible ones visible.
        if let windowFrame, !windowFrame.intersects(frame) {
            let worthListing = !label.isEmpty || (textRoles.contains(role) && !value.isEmpty)
            guard worthListing else { return nil }
            let direction = frame.midY > windowFrame.midY ? "below" : "above"
            return RawElement(
                role: role, label: label, value: value, cgRect: frame,
                ax: AXElementRef(element), offscreen: true, revealHint: direction)
        }

        return RawElement(
            role: role, label: label, value: value, cgRect: frame,
            ax: AXElementRef(element))
    }

    /// kAXPosition + kAXSize → CGRect in global top-left-origin coordinates.
    fileprivate static func axFrame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard
            copyValue(element, kAXPositionAttribute, into: &positionRef) == .success,
            copyValue(element, kAXSizeAttribute, into: &sizeRef) == .success,
            let positionValue = positionRef, let sizeValue = sizeRef,
            CFGetTypeID(positionValue) == AXValueGetTypeID(),
            CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard
            AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// AX hit-test at a global point → pid of the app that owns whatever UI
    /// actually sits there. nil = hit-test failed (callers fail-open).
    /// Runs DETACHED: AX messaging can block up to seconds on a hung app and
    /// the callers sit on the main actor.
    static func hitTestPid(at point: CGPoint) async -> pid_t? {
        await Task.detached(priority: .userInitiated) { () -> pid_t? in
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, 0.5)
            var hitRef: AXUIElement?
            guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
                  let hit = hitRef else { return nil }
            var pid: pid_t = 0
            AXUIElementGetPid(hit, &pid)
            return pid
        }.value
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String {
        var ref: CFTypeRef?
        guard copyValue(element, attribute, into: &ref) == .success,
              let string = ref as? String else { return "" }
        return string
    }

    /// Thin wrapper around AXUIElementCopyAttributeValue that owns the error
    /// out-param — Swift overload resolution rejects a bare `nil` there on
    /// the newer SDKs ("extra argument in call").
    @discardableResult
    fileprivate static func copyValue(
        _ element: AXUIElement,
        _ attribute: String,
        into ref: inout CFTypeRef?
    ) -> AXError {
        // macOS 26 SDK: the C signature dropped the error out-param —
        // AXUIElementCopyAttributeValue(element, attribute, value) only.
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
    }

    // MARK: Numbering + screenshot-space mapping (main actor)

    private static func numberAndMap(
        raw: [RawElement],
        screens: [CompanionScreenInfo]
    ) -> [ScreenUIElement] {
        // AX global coords share the CGEvent space: origin top-left of the
        // primary display. Each display's top-left corner in that space is
        // (frame.minX, primaryHeight - frame.maxY).
        let primaryHeight = NSScreen.screens.first?.frame.height
            ?? screens.first.map { $0.displayFrame.height } ?? 0

        struct ScreenBox {
            let number: Int
            let topLeft: CGPoint
            let widthPoints: CGFloat
            let heightPoints: CGFloat
            let widthPixels: CGFloat
            let heightPixels: CGFloat
        }

        let boxes: [ScreenBox] = screens.enumerated().compactMap { offset, info in
            guard info.screenshotWidthInPixels > 0, info.displayWidthInPoints > 0 else { return nil }
            return ScreenBox(
                number: offset + 1,
                topLeft: CGPoint(
                    x: info.displayFrame.origin.x,
                    y: primaryHeight - info.displayFrame.maxY
                ),
                widthPoints: info.displayWidthInPoints,
                heightPoints: info.displayHeightInPoints,
                widthPixels: info.screenshotWidthInPixels,
                heightPixels: info.screenshotHeightInPixels
            )
        }
        guard !boxes.isEmpty else { return [] }

        // Keep only elements that intersect a captured screen; assign each to
        // the screen with the largest overlap (elements straddling displays).
        // Off-screen elements are appended separately below — never mapped.
        var mapped: [(element: RawElement, rect: CGRect, screen: Int)] = []
        for element in raw where !element.offscreen {
            var best: (box: ScreenBox, overlap: CGFloat, pxRect: CGRect)?
            for box in boxes {
                let screenBounds = CGRect(
                    x: box.topLeft.x, y: box.topLeft.y,
                    width: box.widthPoints, height: box.heightPoints)
                guard screenBounds.intersects(element.cgRect) else { continue }
                let intersection = screenBounds.intersection(element.cgRect)
                let scale = box.widthPixels / box.widthPoints
                let pxRect = CGRect(
                    x: (element.cgRect.minX - box.topLeft.x) * scale,
                    y: (element.cgRect.minY - box.topLeft.y) * scale,
                    width: element.cgRect.width * scale,
                    height: element.cgRect.height * scale)
                if best == nil || intersection.width * intersection.height > best!.overlap {
                    best = (box, intersection.width * intersection.height, pxRect)
                }
            }
            if let best {
                mapped.append((element, best.pxRect, best.box.number))
            }
        }

        // Reading order: screen, then top-to-bottom, left-to-right.
        mapped.sort {
            if $0.screen != $1.screen { return $0.screen < $1.screen }
            if abs($0.element.cgRect.minY - $1.element.cgRect.minY) > 12 {
                return $0.element.cgRect.minY < $1.element.cgRect.minY
            }
            return $0.element.cgRect.minX < $1.element.cgRect.minX
        }

        var numbered: [ScreenUIElement] = mapped.enumerated().map { offset, item in
            ScreenUIElement(
                index: offset + 1,
                role: item.element.role,
                label: item.element.label,
                value: item.element.value,
                cgRect: item.element.cgRect,
                screenshotRect: item.rect,
                screenNumber: item.screen,
                ax: item.element.ax
            )
        }

        // Off-screen elements: appended AFTER every visible element (indices
        // continue), no screenshot mapping (they aren't on screen). Their
        // stale cgRect only assigns an approximate screen for the prompt.
        let offscreenRaw = raw.filter { $0.offscreen }
        for element in offscreenRaw {
            let center = CGPoint(x: element.cgRect.midX, y: element.cgRect.midY)
            var nearest: (number: Int, distance: CGFloat)?
            for box in boxes {
                let bounds = CGRect(
                    x: box.topLeft.x, y: box.topLeft.y,
                    width: box.widthPoints, height: box.heightPoints)
                let dx = max(bounds.minX - center.x, 0, center.x - bounds.maxX)
                let dy = max(bounds.minY - center.y, 0, center.y - bounds.maxY)
                let distance = hypot(dx, dy)
                if nearest == nil || distance < nearest!.distance {
                    nearest = (box.number, distance)
                }
            }
            numbered.append(ScreenUIElement(
                index: numbered.count + 1,
                role: element.role,
                label: element.label,
                value: element.value,
                cgRect: element.cgRect,
                screenshotRect: nil,
                screenNumber: nearest?.number,
                ax: element.ax,
                offscreen: true,
                revealHint: element.revealHint
            ))
        }

        return numbered
    }

    /// "AXButton" → "btn", "AXTextField" → "textfield" — shorter prompt lines.
    private static func roleName(_ role: String) -> String {
        let trimmed = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        return trimmed.lowercased()
    }
}

// MARK: - Element revealer (auto scroll-into-view)

/// Brings a targeted UI element into the visible viewport before the buddy
/// points at it or an [ELCLICK] fires. Two-step, best-effort:
///
/// 1. AX `kAXScrollToVisibleAction` — Chrome/WebKit/AppKit implement this on
///    web nodes, and it's the same primitive VoiceOver uses. Cheap, precise,
///    doesn't move the user's cursor.
/// 2. Synthetic wheel scroll over the element's own window — fallback when
///    the AX action is unsupported. Enough "lines" to cover the measured
///    distance, cursor parked at the window center (never on the element —
///    it may be off-window; hovering there could trigger its own effects).
///
/// After every step the element's frame is RE-READ from AX, so the returned
/// element carries the fresh, real position — never the stale Chrome frame
/// the inventory walk captured. For already-visible elements this still
/// refreshes the frame, closing the inventory→action race window.
enum ScreenElementRevealer {

    struct Outcome {
        let element: ScreenUIElement
        /// True when a scroll step ran (AX action or wheel fallback).
        let revealed: Bool
        /// True when the element ended up fully inside its window (already
        /// visible, or a reveal step brought it in). When false the frame is
        /// still stale/off-window — callers must NOT click such a target
        /// (the click would land on whatever sits under that dead point).
        let inView: Bool
    }

    /// Tolerance when testing "fully inside the window": 2pt horizontal, and
    /// the window's own title bar (~28pt) never overlaps page content, so a
    /// plain frame containment test is safe — clipped and off-screen
    /// elements fail it, visible ones pass.
    private static let edgeTolerance: CGFloat = 2

    /// Runs the reveal off-main (AX + CGEvent calls can block up to 1s).
    static func reveal(_ element: ScreenUIElement) async -> Outcome {
        guard let ax = element.ax else {
            return Outcome(element: element, revealed: false, inView: true)
        }
        return await Task.detached(priority: .userInitiated) { () -> Outcome in
            revealSync(element: element, ax: ax)
        }.value
    }

    private static func revealSync(
        element: ScreenUIElement,
        ax: AXElementRef
    ) -> Outcome {
        // 1. Live frame + containing window element (raised before any wheel
        //    step so the scroll lands on THIS window, not one stacked on top).
        let frame = ax.freshFrame() ?? element.cgRect
        guard let (windowElement, windowFrame) = enclosingWindow(of: ax.raw) else {
            // No window found — still refresh the frame (catches stale coords);
            // containment can't be verified, so assume in view.
            return Outcome(element: refreshed(element, frame: frame), revealed: false, inView: true)
        }

        func contained(_ f: CGRect) -> Bool {
            windowFrame.insetBy(dx: edgeTolerance, dy: edgeTolerance).contains(f)
        }

        // 2. Already fully visible? Just refresh the frame and move on.
        if contained(frame) {
            return Outcome(element: refreshed(element, frame: frame), revealed: false, inView: true)
        }

        AXUIElementPerformAction(windowElement, "AXRaise" as CFString)

        // 3. AX scroll-to-visible (no cursor movement). The constant
        // kAXScrollToVisibleAction isn't exported to Swift on newer SDKs —
        // pass its canonical CFString value directly. Long-distance smooth
        // scrolls take 500-900ms — poll, don't sleep once and hope.
        if AXUIElementPerformAction(ax.raw, "AXScrollToVisible" as CFString) == .success {
            if waitForContainment(ax: ax, windowFrame: windowFrame, budgetMs: 1_200) {
                return Outcome(
                    element: refreshed(element, frame: ax.freshFrame() ?? frame),
                    revealed: true, inView: true)
            }
        }

        // 4. Wheel fallback: repeated bursts sized by the REMAINING distance
        // until the element is contained or the burst budget runs out. A
        // single 15-line burst covers only a few hundred pixels — settings
        // pages put controls whole viewports further down, which is exactly
        // the "never auto-scrolls far enough" bug this loop fixes.
        var scrolled = false
        for _ in 0..<10 {
            let fresh = ax.freshFrame() ?? frame
            if contained(fresh) { break }
            let direction = fresh.midY > windowFrame.midY ? "down" : "up"
            let distance = abs(fresh.midY - windowFrame.midY)
            let lines = max(3, min(15, Int(ceil(distance / 28))))
            wheelScroll(window: windowFrame, direction: direction, lines: lines)
            scrolled = true
            usleep(400_000) // smooth-scroll animations need real time to land
        }

        let finalFrame = ax.freshFrame() ?? frame
        let inView = contained(finalFrame)
        return Outcome(element: refreshed(element, frame: finalFrame), revealed: scrolled, inView: inView)
    }

    /// Polls the element's live frame until it lands inside the window
    /// (scroll animations run 300-900ms) or the budget expires.
    private static func waitForContainment(
        ax: AXElementRef,
        windowFrame: CGRect,
        budgetMs: Int
    ) -> Bool {
        var waitedMs = 0
        while waitedMs < budgetMs {
            usleep(150_000)
            waitedMs += 150
            if let f = ax.freshFrame(),
               windowFrame.insetBy(dx: edgeTolerance, dy: edgeTolerance).contains(f) {
                return true
            }
        }
        return false
    }

    /// Element copy with a fresh AX frame. screenshotRect stays nil/stale —
    /// consumers (buddy flight, click) work in CG space; the element highlight
    /// overlay simply skips stale rects.
    private static func refreshed(_ element: ScreenUIElement, frame: CGRect) -> ScreenUIElement {
        ScreenUIElement(
            index: element.index,
            role: element.role,
            label: element.label,
            value: element.value,
            cgRect: frame,
            screenshotRect: element.offscreen ? nil : element.screenshotRect,
            screenNumber: element.screenNumber,
            ax: element.ax,
            offscreen: element.offscreen,
            revealHint: element.revealHint
        )
    }

    /// Nearest enclosing AXWindow element + frame — kAXWindowAttribute first,
    /// then a parent climb (max 20 hops) reading the role at each step. Named
    /// `enclosing…` so a local `windowFrame` can't shadow it. The CF-bridge
    /// casts never trap (Swift guarantees CF class casts always succeed);
    /// bogus refs are filtered by axFrame's attribute-copy failures instead.
    private static func enclosingWindow(of element: AXUIElement) -> (AXUIElement, CGRect)? {
        var attrRef: CFTypeRef?
        if ScreenInspector.copyValue(element, kAXWindowAttribute, into: &attrRef) == .success, let attr = attrRef {
            // CF-bridge cast: Swift guarantees it never traps for CF class
            // types; axFrame below is the real validator (bad refs fail the
            // attribute copy and return nil).
            let candidate = attr as! AXUIElement
            if let frame = ScreenInspector.axFrame(of: candidate) {
                return (candidate, frame)
            }
        }

        var current: AXUIElement = element
        for _ in 0..<20 {
            var roleRef: CFTypeRef?
            ScreenInspector.copyValue(current, kAXRoleAttribute, into: &roleRef)
            if (roleRef as? String) == "AXWindow",
               let frame = ScreenInspector.axFrame(of: current) {
                return (current, frame)
            }
            var parentRef: CFTypeRef?
            guard ScreenInspector.copyValue(current, kAXParentAttribute, into: &parentRef) == .success,
                  let parentRef else { return nil }
            current = parentRef as! AXUIElement
        }
        return nil
    }

    /// One burst of wheel events at the center of `window` (CG space). Down
    /// is negative wheel1 — same convention as CompanionActionExecutor.
    private static func wheelScroll(window: CGRect, direction: String, lines: Int) {
        let center = CGPoint(x: window.midX, y: window.midY)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                              mouseCursorPosition: center, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
        usleep(30_000)

        let signed = direction == "up" ? Int32(lines) : -Int32(lines)
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: signed,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        event.post(tap: .cghidEventTap)
    }
}
