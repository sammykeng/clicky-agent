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
    let cgRect: CGRect
    /// Frame in the target screen's screenshot pixel space, or nil when the
    /// element sits off every captured screen.
    let screenshotRect: CGRect?
    /// 1-based screen number (Claude's image-label numbering), or nil.
    let screenNumber: Int?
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
            "to click one of these, use [ELCLICK:index] — it always lands dead center. prefer it over [CLICK:x,y] whenever the element is listed here:",
        ]

        var currentScreen: Int?
        for element in elements {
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
        return lines.joined(separator: "\n")
    }

    // MARK: Raw walk (runs off-main)

    /// Intermediate frame straight from AX — global top-left-origin coords.
    private struct RawElement: Sendable {
        let role: String
        let label: String
        let value: String
        let cgRect: CGRect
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

    private static func walkAllApps() -> [RawElement] {
        guard AXIsProcessTrusted() else { return [] }

        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .sorted { a, b in
                if a.isActive != b.isActive { return a.isActive }
                return (a.localizedName ?? "") < (b.localizedName ?? "")
            }

        var all: [RawElement] = []
        for app in apps.prefix(12) {
            all.append(contentsOf: walkApp(app.processIdentifier))
            if all.count >= maxKeptPerApp * 6 { break }
        }
        return all
    }

    private static func walkApp(_ pid: pid_t) -> [RawElement] {
        let appElement = AXUIElementCreateApplication(pid)
        // 1s messaging timeout per attribute call so a hung app can't block
        // the walk forever (default is effectively infinite for remote apps).
        AXUIElementSetMessagingTimeout(appElement, 1.0)

        var windowsRef: CFTypeRef?
        let result = copyValue(appElement, kAXWindowsAttribute, into: &windowsRef)
        guard result == .success, let windows = windowsRef as? [AXUIElement] else { return [] }

        var kept: [RawElement] = []
        var visited = 0
        for window in windows.prefix(12) {
            walk(element: window, depth: 0, kept: &kept, visited: &visited)
        }
        return kept
    }

    private static func walk(
        element: AXUIElement,
        depth: Int,
        kept: inout [RawElement],
        visited: inout Int
    ) {
        guard depth <= 14, visited < maxNodesPerApp else { return }
        visited += 1

        var roleRef: CFTypeRef?
        copyValue(element, kAXRoleAttribute, into: &roleRef)
        let role = roleRef as? String ?? "AXUnknown"

        // Containers: don't emit, but keep walking into children (buttons live
        // inside AXGroup/AXSplitGroup/etc).
        let isContainer = !keepRoles.contains(role)

        if !isContainer {
            if let raw = readElement(element, role: role) {
                kept.append(raw)
                if kept.count >= maxKeptPerApp { return }
            }
        }

        var childrenRef: CFTypeRef?
        let result = copyValue(element, kAXChildrenAttribute, into: &childrenRef)
        guard result == .success, let children = childrenRef as? [AXUIElement] else { return }
        for child in children.prefix(maxChildrenPerNode) {
            walk(element: child, depth: depth + 1, kept: &kept, visited: &visited)
            if kept.count >= maxKeptPerApp { return }
        }
    }

    private static func readElement(_ element: AXUIElement, role: String) -> RawElement? {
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

        return RawElement(role: role, label: label, value: value, cgRect: frame)
    }

    /// kAXPosition + kAXSize → CGRect in global top-left-origin coordinates.
    private static func axFrame(of element: AXUIElement) -> CGRect? {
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
    private static func copyValue(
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
        var mapped: [(element: RawElement, rect: CGRect, screen: Int)] = []
        for element in raw {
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

        return mapped.enumerated().map { offset, item in
            ScreenUIElement(
                index: offset + 1,
                role: item.element.role,
                label: item.element.label,
                value: item.element.value,
                cgRect: item.element.cgRect,
                screenshotRect: item.rect,
                screenNumber: item.screen
            )
        }
    }

    /// "AXButton" → "btn", "AXTextField" → "textfield" — shorter prompt lines.
    private static func roleName(_ role: String) -> String {
        let trimmed = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        return trimmed.lowercased()
    }
}
