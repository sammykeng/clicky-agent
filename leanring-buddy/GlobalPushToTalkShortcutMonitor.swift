//
//  GlobalPushToTalkShortcutMonitor.swift
//  leanring-buddy
//
//  Captures push-to-talk keyboard shortcuts while makesomething is running in the
//  background. Uses a listen-only CGEvent tap so modifier-only shortcuts like
//  ctrl + option behave more like a real system-wide voice tool.
//

import AppKit
import Combine
import CoreGraphics
import Foundation

final class GlobalPushToTalkShortcutMonitor: ObservableObject {
    let shortcutTransitionPublisher = PassthroughSubject<BuddyPushToTalkShortcut.ShortcutTransition, Never>()

    /// Fires every time the chat bar shortcut completes a press (edge, not
    /// hold). CompanionManager toggles the floating chat bar on each event.
    let chatBarTogglePublisher = PassthroughSubject<Void, Never>()

    /// Fires when Escape is tapped twice quickly in a row (within
    /// `doubleEscapeWindowSeconds`). CompanionManager hard-stops the AI:
    /// cancels the in-flight response, TTS and automation burst.
    let doubleEscapePublisher = PassthroughSubject<Void, Never>()

    /// Max gap between the two Escape keyDowns that still counts as a
    /// double-tap. The tap is listen-only, so a single Escape still reaches
    /// the focused app untouched.
    static let doubleEscapeWindowSeconds: TimeInterval = 0.4
    private var lastEscapeKeyDownTime: TimeInterval = 0

    private var globalEventTap: CFMachPort?
    private var globalEventTapRunLoopSource: CFRunLoopSource?
    /// Mutated exclusively from the CGEvent tap callback, which runs on
    /// `CFRunLoopGetMain()` and therefore always executes on the main thread.
    /// Published so the overlay can hide immediately on key release without
    /// waiting for the async dictation state pipeline to catch up.
    @Published private(set) var isShortcutCurrentlyPressed = false

    /// Edge-detection state for the modifier-only chat bar shortcut
    /// (option + shift). Also mutated only from the event tap callback on
    /// the main run loop.
    private var isChatShortcutCurrentlyPressed = false

    deinit {
        stop()
    }

    func start() {
        // If the event tap is already running, don't restart it.
        // Restarting resets isShortcutCurrentlyPressed, which would kill
        // the waveform overlay mid-press when the permission poller calls
        // refreshAllPermissions → start() every few seconds.
        guard globalEventTap == nil else { return }

        let monitoredEventTypes: [CGEventType] = [.flagsChanged, .keyDown, .keyUp]
        let eventMask = monitoredEventTypes.reduce(CGEventMask(0)) { currentMask, eventType in
            currentMask | (CGEventMask(1) << eventType.rawValue)
        }

        let eventTapCallback: CGEventTapCallBack = { _, eventType, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }

            let globalPushToTalkShortcutMonitor = Unmanaged<GlobalPushToTalkShortcutMonitor>
                .fromOpaque(userInfo)
                .takeUnretainedValue()

            return globalPushToTalkShortcutMonitor.handleGlobalEventTap(
                eventType: eventType,
                event: event
            )
        }

        guard let globalEventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            print("⚠️ Global push-to-talk: couldn't create CGEvent tap")
            return
        }

        guard let globalEventTapRunLoopSource = CFMachPortCreateRunLoopSource(
            kCFAllocatorDefault,
            globalEventTap,
            0
        ) else {
            CFMachPortInvalidate(globalEventTap)
            print("⚠️ Global push-to-talk: couldn't create event tap run loop source")
            return
        }

        self.globalEventTap = globalEventTap
        self.globalEventTapRunLoopSource = globalEventTapRunLoopSource

        CFRunLoopAddSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: globalEventTap, enable: true)
    }

    func stop() {
        isShortcutCurrentlyPressed = false

        if let globalEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
            self.globalEventTapRunLoopSource = nil
        }

        if let globalEventTap {
            CFMachPortInvalidate(globalEventTap)
            self.globalEventTap = nil
        }
    }

    private func handleGlobalEventTap(
        eventType: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            if let globalEventTap {
                CGEvent.tapEnable(tap: globalEventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let eventKeyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let shortcutTransition = BuddyPushToTalkShortcut.shortcutTransition(
            for: eventType,
            keyCode: eventKeyCode,
            modifierFlagsRawValue: event.flags.rawValue,
            wasShortcutPreviouslyPressed: isShortcutCurrentlyPressed
        )

        switch shortcutTransition {
        case .none:
            break
        case .pressed:
            isShortcutCurrentlyPressed = true
            shortcutTransitionPublisher.send(.pressed)
        case .released:
            isShortcutCurrentlyPressed = false
            shortcutTransitionPublisher.send(.released)
        }

        handleChatBarShortcut(
            eventType: eventType,
            event: event,
            keyCode: eventKeyCode,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
                .intersection(.deviceIndependentFlagsMask)
        )

        handleEscapeDoubleTap(
            eventType: eventType,
            keyCode: eventKeyCode,
            isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        )

        return Unmanaged.passUnretained(event)
    }

    /// Detects Escape tapped twice in quick succession (edge-detected, no
    /// autorepeat) and fires doubleEscapePublisher. Callback runs on the main
    /// run loop, so the timestamp state needs no locking.
    private func handleEscapeDoubleTap(
        eventType: CGEventType,
        keyCode: UInt16,
        isAutorepeat: Bool
    ) {
        guard eventType == .keyDown, keyCode == 53, !isAutorepeat else { return } // 53 = kVK_Escape

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEscapeKeyDownTime <= Self.doubleEscapeWindowSeconds {
            lastEscapeKeyDownTime = 0
            AIDebugLog.shared.log(.stage, "double-esc — stopping AI")
            doubleEscapePublisher.send()
        } else {
            lastEscapeKeyDownTime = now
        }
    }

    /// Detects a completed chat bar shortcut press and fires
    /// chatBarTogglePublisher. Modifier-only shortcuts edge-detect on
    /// flagsChanged; key combos fire once per keyDown (skips autorepeat).
    private func handleChatBarShortcut(
        eventType: CGEventType,
        event: CGEvent,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        let option = BuddyChatBarShortcut.current

        if let modifierOnlyFlags = option.modifierOnlyFlags {
            guard eventType == .flagsChanged else { return }

            let isPressed = modifierFlags.contains(modifierOnlyFlags)

            if isPressed && !isChatShortcutCurrentlyPressed {
                chatBarTogglePublisher.send()
            }
            isChatShortcutCurrentlyPressed = isPressed
            return
        }

        guard
            eventType == .keyDown,
            event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
            keyCode == option.keyCode,
            let comboFlags = option.comboModifierFlags,
            modifierFlags.isSuperset(of: comboFlags)
        else { return }

        chatBarTogglePublisher.send()
    }
}
