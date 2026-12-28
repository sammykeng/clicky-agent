//
//  ElementBoxesOverlay.swift
//  leanring-buddy
//
//  Debug toggle for the AI debug window: draws a live, continuously
//  refreshed box around every ui element the accessibility inventory can
//  see — the same inventory the LLM receives for [ELCLICK:n]. Purely a
//  VISUALIZATION: toggling it never touches the AI pipeline (the inventory
//  is recomputed per utterance regardless), so hidden == AI still sees.
//
//  Performance contract (cheap enough to leave on):
//  - No screenshot capture: screen geometry is derived from NSScreen
//    frames × backingScaleFactor (identical pixel→point mapping the
//    pipeline uses), so ScreenCaptureKit/JPEG encode never runs here.
//  - One AX walk per refresh interval, off the main actor (inside
//    ScreenInspector.inspectAll, same as the real pipeline).
//  - Overlay windows are created once per screen and their hosting view's
//    rootView is swapped in place — no window teardown, no fade flicker,
//    no layer churn per refresh.
//

import AppKit
import Combine
import SwiftUI

// MARK: - Controller

@MainActor
final class ElementBoxesOverlayController: ObservableObject {
    static let shared = ElementBoxesOverlayController()

    @Published private(set) var isEnabled = false
    /// Element count from the last refresh — shown live on the toggle button
    /// so the user can see the walk is actually running.
    @Published private(set) var lastElementCount = 0

    private var overlayWindows: [ElementBoxesOverlayWindow] = []
    private var refreshTask: Task<Void, Never>?

    /// 4s: each refresh is a full AX walk of every app; macOS throttles
    /// accessibility clients that call too aggressively (the walk then
    /// returns degraded trees and the overlay lies about the inventory).
    /// 2s reliably tripped that quota with Safari/Chromium in front.
    private static let refreshIntervalSeconds: TimeInterval = 4.0
    /// Non-private: the overlay view (same file) reads it too.
    static let boxColorHex = "#22d3ee"
    /// Index labels only fit on boxes at least this big in screenshot
    /// pixels (~2× display points on Retina) — otherwise a dense UI drowns
    /// in overlapping labels.
    private static let minLabelWidthPixels: CGFloat = 30
    private static let minLabelHeightPixels: CGFloat = 14
    /// Safety cap so a pathological window can't create thousands of layers.
    private static let maxBoxesPerScreen = 400

    private init() {}

    func toggle() {
        setEnabled(!isEnabled)
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled

        if enabled {
            AIDebugLog.shared.log(
                .stage,
                "element boxes: ON — live overlay refreshing every \(Int(Self.refreshIntervalSeconds))s (debug only, AI inventory unaffected)"
            )
            rebuildWindows()
            refreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshOnce()
                    try? await Task.sleep(nanoseconds: UInt64(Self.refreshIntervalSeconds * 1_000_000_000))
                }
            }
        } else {
            refreshTask?.cancel()
            refreshTask = nil
            for window in overlayWindows {
                window.orderOut(nil)
            }
            overlayWindows = []
            lastElementCount = 0
            AIDebugLog.shared.log(.stage, "element boxes: OFF — screen clear, AI inventory unaffected")
        }
    }

    // MARK: Refresh loop

    private func refreshOnce() async {
        let screens = Self.currentScreenInfos()
        guard !screens.isEmpty else {
            lastElementCount = 0
            return
        }

        // Keep one window per screen (plug/unplug while the toggle is on).
        if screens.count != overlayWindows.count {
            rebuildWindows()
        }

        let elements = await ScreenInspector.inspectAll(screens: screens)
        guard isEnabled, !Task.isCancelled else { return }
        // Only boxes actually drawn count — off-screen inventory rows carry
        // no screenshotRect and are skipped below.
        lastElementCount = elements.filter { $0.screenshotRect != nil }.count

        // Group into window-local boxes per screen (1-based screen numbers,
        // matching the pipeline's image labels).
        var boxesByScreen: [Int: [ElementBoxModel]] = [:]
        for element in elements {
            guard let rect = element.screenshotRect, rect.width > 1, rect.height > 1 else { continue }
            guard let screenNumber = element.screenNumber,
                  screens.indices.contains(screenNumber - 1) else { continue }
            let info = screens[screenNumber - 1]
            guard let topLeft = CompanionAutomation.overlayLocalPoint(x: rect.minX, y: rect.minY, info: info),
                  let bottomRight = CompanionAutomation.overlayLocalPoint(x: rect.maxX, y: rect.maxY, info: info) else { continue }

            let localRect = CGRect(
                x: min(topLeft.x, bottomRight.x),
                y: min(topLeft.y, bottomRight.y),
                width: abs(bottomRight.x - topLeft.x),
                height: abs(bottomRight.y - topLeft.y)
            )
            let label = (rect.width >= Self.minLabelWidthPixels && rect.height >= Self.minLabelHeightPixels)
                ? "#\(element.index)"
                : nil
            boxesByScreen[screenNumber, default: []].append(
                ElementBoxModel(id: element.index, rect: localRect, label: label)
            )
        }

        for window in overlayWindows {
            guard let screenNumber = window.screenNumber else { continue }
            let boxes = Array((boxesByScreen[screenNumber] ?? []).prefix(Self.maxBoxesPerScreen))
            window.updateBoxes(boxes)
        }
    }

    // MARK: Windows

    private func rebuildWindows() {
        for window in overlayWindows {
            window.orderOut(nil)
        }
        overlayWindows = []

        for (index, screen) in NSScreen.screens.enumerated() {
            let window = ElementBoxesOverlayWindow(contentRect: screen.frame, screenNumber: index + 1)
            window.orderFrontRegardless()
            overlayWindows.append(window)
        }
    }

    /// Screenshot-space info built straight from NSScreen — no capture.
    /// screenshotWidthInPixels = frame × scale matches what
    /// CompanionScreenCaptureUtility produces, so the pixel→point mapping
    /// (all the overlay needs) is identical to the real pipeline.
    private static func currentScreenInfos() -> [CompanionScreenInfo] {
        var infos: [CompanionScreenInfo] = []
        for (index, screen) in NSScreen.screens.enumerated() {
            let frame = screen.frame
            let scale = screen.backingScaleFactor
            infos.append(
                CompanionScreenInfo(
                    screenshotWidthInPixels: frame.width * scale,
                    screenshotHeightInPixels: frame.height * scale,
                    displayWidthInPoints: frame.width,
                    displayHeightInPoints: frame.height,
                    displayFrame: frame,
                    isCursorScreen: index == 0
                )
            )
        }
        return infos
    }
}

// MARK: - Model

/// One drawn box, in overlay-window local points (top-left origin).
struct ElementBoxModel: Identifiable {
    let id: Int
    let rect: CGRect
    let label: String?
}

// MARK: - Overlay window

/// Borderless, click-through, transparent per-screen overlay. Created once
/// per screen while the toggle is on; refreshes swap the hosting view's
/// rootView in place (no flicker, no window churn).
final class ElementBoxesOverlayWindow: NSWindow {
    private let hostingView: NSHostingView<ElementBoxesOverlayView>

    let screenNumber: Int?

    /// Stored properties are initialized before super.init (Swift rule),
    /// and contentView is swapped in afterwards.
    init(contentRect: NSRect, screenNumber: Int) {
        let initialView = NSHostingView(rootView: ElementBoxesOverlayView(boxes: []))
        hostingView = initialView
        self.screenNumber = screenNumber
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
        contentView = hostingView
    }

    /// In-place content swap — SwiftUI diffs and redraws the Canvas only.
    func updateBoxes(_ boxes: [ElementBoxModel]) {
        hostingView.rootView = ElementBoxesOverlayView(boxes: boxes)
    }
}

// MARK: - Overlay view

/// Stateless Canvas: strokes every element's box plus its #index label.
/// No animation, no timers — redraws exactly when the model changes.
struct ElementBoxesOverlayView: View {
    let boxes: [ElementBoxModel]

    var body: some View {
        Canvas { context, _ in
            let color = Color(hex: ElementBoxesOverlayController.boxColorHex)
            for box in boxes {
                context.stroke(
                    Path(box.rect),
                    with: .color(color.opacity(0.9)),
                    lineWidth: 1.5
                )

                guard let label = box.label else { continue }
                let fontSize: CGFloat = 12
                let labelWidth = max(CGFloat(label.count) * fontSize * 0.62 + 10, 26)
                let labelHeight = fontSize * 1.5
                // Above the box's top-left corner, clamped inside the screen.
                let labelOrigin = CGPoint(
                    x: min(box.rect.minX, max(0, box.rect.maxX - labelWidth)),
                    y: max(0, box.rect.minY - labelHeight - 2)
                )
                let labelRect = CGRect(
                    x: labelOrigin.x,
                    y: labelOrigin.y,
                    width: labelWidth,
                    height: labelHeight
                )
                let background = Path(roundedRect: labelRect, cornerRadius: 4)
                context.fill(background, with: .color(.black.opacity(0.6)))
                context.draw(
                    Text(label)
                        .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
                        .foregroundColor(color),
                    at: CGPoint(x: labelRect.midX, y: labelRect.midY)
                )
            }
        }
        .allowsHitTesting(false)
    }
}
