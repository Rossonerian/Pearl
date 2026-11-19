import Foundation

public enum KeyModifier: String, Sendable, CaseIterable, Hashable {
    case command, option, control, shift, function
}

/// A parsed keyboard chord: a macOS virtual key code plus modifiers.
public struct KeyChord: Sendable, Hashable {
    public let keyCode: UInt16
    public let modifiers: Set<KeyModifier>

    public init(keyCode: UInt16, modifiers: Set<KeyModifier>) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Canonical text form, for example "cmd+shift+n".
    public var canonical: String {
        var parts: [String] = []
        if modifiers.contains(.command) { parts.append("cmd") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.function) { parts.append("fn") }
        parts.append(KeyShortcutParser.name(forKeyCode: keyCode) ?? String(keyCode))
        return parts.joined(separator: "+")
    }
}

/// Parses strings such as "cmd+shift+n", "cmd+opt+esc" or "return" into key codes.
public enum KeyShortcutParser {

    /// Returns nil for unknown keys or unknown modifiers.
    public static func parse(_ raw: String) -> KeyChord? {
        let parts = raw.lowercased()
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, !key.isEmpty, let code = keyCodes[key] else { return nil }

        var modifiers: Set<KeyModifier> = []
        for part in parts.dropLast() {
            guard let modifier = modifierAliases[part] else { return nil }
            modifiers.insert(modifier)
        }
        return KeyChord(keyCode: code, modifiers: modifiers)
    }

    /// Reverse lookup for canonical names (used for diagnostics and matching).
    static func name(forKeyCode code: UInt16) -> String? {
        if let preferred = preferredNames[code] { return preferred }
        // Every other key code in the table is unique, so this lookup is deterministic.
        return keyCodes.first { $0.value == code }?.key
    }

    private static let preferredNames: [UInt16: String] = [
        0x24: "return", 0x30: "tab", 0x31: "space", 0x33: "delete", 0x35: "esc", 0x75: "forwarddelete",
        0x73: "home", 0x77: "end", 0x74: "pageup", 0x79: "pagedown",
        0x7B: "left", 0x7C: "right", 0x7D: "down", 0x7E: "up"
    ]

    private static let modifierAliases: [String: KeyModifier] = [
        "cmd": .command, "command": .command, "⌘": .command,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "ctrl": .control, "control": .control, "⌃": .control,
        "shift": .shift, "⇧": .shift,
        "fn": .function
    ]

    /// Virtual key codes from Carbon's Events.h (kVK_*). ANSI layout.
    private static let keyCodes: [String: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
        "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
        "return": 0x24, "enter": 0x24, "tab": 0x30, "space": 0x31,
        "delete": 0x33, "backspace": 0x33, "escape": 0x35, "esc": 0x35,
        "forwarddelete": 0x75, "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79,
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
        "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F
    ]
}
