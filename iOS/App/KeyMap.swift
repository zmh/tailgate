import UIKit

/// Translates iOS keyboard input into what the Mac expects: its virtual key codes and CGEventFlags.
enum KeyMap {
    // CGEventFlags
    static let capsLock: UInt64 = 0x10000
    static let shift: UInt64 = 0x20000
    static let control: UInt64 = 0x40000
    static let option: UInt64 = 0x80000
    static let command: UInt64 = 0x100000

    static func flags(_ m: UIKeyModifierFlags) -> UInt64 {
        var f: UInt64 = 0
        if m.contains(.alphaShift) { f |= capsLock }
        if m.contains(.shift) { f |= shift }
        if m.contains(.control) { f |= control }
        if m.contains(.alternate) { f |= option }
        if m.contains(.command) { f |= command }
        return f
    }

    private static let letters: [UInt16] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6]
    private static let digits: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29] // 1…9, 0
    private static let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    private static let special: [Int: UInt16] = [
        0x28: 36, 0x29: 53, 0x2A: 51, 0x2B: 48, 0x2C: 49, 0x2D: 27, 0x2E: 24, 0x2F: 33, 0x30: 30, 0x31: 42,
        0x33: 41, 0x34: 39, 0x35: 50, 0x36: 43, 0x37: 47, 0x38: 44, 0x39: 57,
        0x4A: 115, 0x4B: 116, 0x4C: 117, 0x4D: 119, 0x4E: 121, 0x4F: 124, 0x50: 123, 0x51: 125, 0x52: 126,
        0x58: 76, 0x64: 10,
        0xE0: 59, 0xE1: 56, 0xE2: 58, 0xE3: 55, 0xE4: 62, 0xE5: 60, 0xE6: 61, 0xE7: 54,
    ]

    /// The Mac key code for a key on a hardware keyboard.
    static func keyCode(_ usage: UIKeyboardHIDUsage) -> UInt16? {
        let u = usage.rawValue
        switch u {
        case 0x04...0x1D: return letters[u - 0x04]
        case 0x1E...0x27: return digits[u - 0x1E]
        case 0x3A...0x45: return functionKeys[u - 0x3A]
        default: return special[u]
        }
    }

    /// Whether a hardware key is a modifier, and which flag it carries.
    static func modifier(_ usage: UIKeyboardHIDUsage) -> UInt64? {
        switch usage.rawValue {
        case 0xE0, 0xE4: return control
        case 0xE1, 0xE5: return shift
        case 0xE2, 0xE6: return option
        case 0xE3, 0xE7: return command
        case 0x39: return capsLock
        default: return nil
        }
    }

    private static let plain: [Character: UInt16] = {
        var m: [Character: UInt16] = [" ": 49, "\n": 36, "\t": 48,
                                      "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39, "`": 50, ",": 43, ".": 47, "/": 44]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { m[c] = letters[i] }
        for (i, c) in "1234567890".enumerated() { m[c] = digits[i] }
        return m
    }()

    private static let shifted: [Character: UInt16] = {
        var m: [Character: UInt16] = ["_": 27, "+": 24, "{": 33, "}": 30, "|": 42, ":": 41, "\"": 39, "~": 50, "<": 43, ">": 47, "?": 44]
        for (i, c) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".enumerated() { m[c] = letters[i] }
        for (i, c) in "!@#$%^&*()".enumerated() { m[c] = digits[i] }
        return m
    }()

    /// The key (on a U.S. layout) that types `c`, for text from the on-screen keyboard. Nil for
    /// characters a Mac keyboard can't type with one key press.
    static func key(for c: Character) -> (code: UInt16, shift: Bool)? {
        if let k = plain[c] { return (k, false) }
        if let k = shifted[c] { return (k, true) }
        return nil
    }
}
