//
//  BuddyChatBarShortcut.swift
//  leanring-buddy
//
//  The global shortcut that toggles the Clicky chat bar — a small floating
//  input where the user types a message to the AI (instead of speaking).
//  Mirrors BuddyPushToTalkShortcut.ShortcutOption's shape so the monitor can
//  detect both with the same listen-only CGEvent tap.
//
//  Defaults to option + shift so it never collides with the default
//  push-to-talk shortcut (ctrl + option).
//

import AppKit

enum BuddyChatBarShortcut: String, CaseIterable {
    case optionShift
    case controlShiftSpace
    case commandPeriod
    case commandComma

    var displayText: String {
        switch self {
        case .optionShift:
            return "option + shift"
        case .controlShiftSpace:
            return "ctrl + shift + space"
        case .commandPeriod:
            return "cmd + ."
        case .commandComma:
            return "cmd + ,"
        }
    }

    var keyCapsuleLabels: [String] {
        switch self {
        case .optionShift:
            return ["option", "shift"]
        case .controlShiftSpace:
            return ["ctrl", "shift", "space"]
        case .commandPeriod:
            return ["cmd", "."]
        case .commandComma:
            return ["cmd", ","]
        }
    }

    /// Virtual keycode for key-combo options (space = 49, period = 47,
    /// comma = 43). Modifier-only options return nil.
    var keyCode: UInt16? {
        switch self {
        case .optionShift:
            return nil
        case .controlShiftSpace:
            return 49
        case .commandPeriod:
            return 47
        case .commandComma:
            return 43
        }
    }

    var modifierOnlyFlags: NSEvent.ModifierFlags? {
        switch self {
        case .optionShift:
            return [.option, .shift]
        case .controlShiftSpace, .commandPeriod, .commandComma:
            return nil
        }
    }

    var comboModifierFlags: NSEvent.ModifierFlags? {
        switch self {
        case .optionShift:
            return nil
        case .controlShiftSpace:
            return [.control, .shift]
        case .commandPeriod, .commandComma:
            return [.command]
        }
    }

    // MARK: - Persistence

    private static let shortcutDefaultsKey = "buddyChatBarShortcutOption"

    static var current: BuddyChatBarShortcut = {
        let raw = UserDefaults.standard.string(forKey: shortcutDefaultsKey)
        return BuddyChatBarShortcut(rawValue: raw ?? "") ?? .optionShift
    }()

    static func setCurrent(_ option: BuddyChatBarShortcut) {
        current = option
        UserDefaults.standard.set(option.rawValue, forKey: shortcutDefaultsKey)
    }
}
