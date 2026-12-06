import UIKit

/// Turns keys from an iPhone's or iPad's keyboard into the Mac key codes and modifier flags the server
/// types with. A hardware keyboard reports USB key usages; a Mac's codes are its own.
enum MacKeys {
    /// The Mac key code for a USB keyboard usage, or nil for a key a Mac does not have.
    static func code(for usage: UIKeyboardHIDUsage) -> Int? {
        usageToCode[usage.rawValue]
    }

    /// The modifier flag a modifier key sets, as CGEventFlags bits.
    static func modifierFlag(for usage: UIKeyboardHIDUsage) -> UInt64? {
        switch usage {
        case .keyboardLeftShift, .keyboardRightShift: return shift
        case .keyboardLeftControl, .keyboardRightControl: return control
        case .keyboardLeftAlt, .keyboardRightAlt: return option
        case .keyboardLeftGUI, .keyboardRightGUI: return command
        case .keyboardCapsLock: return capsLock
        default: return nil
        }
    }

    static let capsLock: UInt64 = 0x10000
    static let shift: UInt64 = 0x20000
    static let control: UInt64 = 0x40000
    static let option: UInt64 = 0x80000
    static let command: UInt64 = 0x100000

    /// The flags held, as the server's CGEventFlags.
    static func flags(_ modifiers: UIKeyModifierFlags) -> UInt64 {
        var flags: UInt64 = 0
        if modifiers.contains(.alphaShift) { flags |= capsLock }
        if modifiers.contains(.shift) { flags |= shift }
        if modifiers.contains(.control) { flags |= control }
        if modifiers.contains(.alternate) { flags |= option }
        if modifiers.contains(.command) { flags |= command }
        return flags
    }

    static let returnKey = 0x24
    static let tab = 0x30
    static let delete = 0x33
    static let escape = 0x35
    static let leftArrow = 0x7B
    static let rightArrow = 0x7C
    static let downArrow = 0x7D
    static let upArrow = 0x7E

    /// The key for a letter or digit on a US keyboard, for the on-screen keyboard's shortcuts such as ⌘C.
    static func code(for character: Character) -> Int? {
        guard let usage = characterUsage[Character(character.lowercased())] else { return nil }
        return usageToCode[usage]
    }

    private static let characterUsage: [Character: Int] = {
        var table: [Character: Int] = [:]
        for (offset, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() { table[letter] = 4 + offset }
        for (offset, digit) in "1234567890".enumerated() { table[digit] = 30 + offset }
        let punctuation: [Character: Int] = [
            "-": 45, "=": 46, "[": 47, "]": 48, "\\": 49, ";": 51, "'": 52, "`": 53, ",": 54, ".": 55, "/": 56, " ": 44,
        ]
        return table.merging(punctuation) { first, _ in first }
    }()

    /// USB HID keyboard usages (page 7) to macOS virtual key codes (Carbon's kVK_ constants).
    private static let usageToCode: [Int: Int] = [
        4: 0x00, 5: 0x0B, 6: 0x08, 7: 0x02, 8: 0x0E, 9: 0x03, 10: 0x05, 11: 0x04, 12: 0x22, 13: 0x26, 14: 0x28,
        15: 0x25, 16: 0x2E, 17: 0x2D, 18: 0x1F, 19: 0x23, 20: 0x0C, 21: 0x0F, 22: 0x01, 23: 0x11, 24: 0x20, 25: 0x09,
        26: 0x0D, 27: 0x07, 28: 0x10, 29: 0x06,
        30: 0x12, 31: 0x13, 32: 0x14, 33: 0x15, 34: 0x17, 35: 0x16, 36: 0x1A, 37: 0x1C, 38: 0x19, 39: 0x1D,
        40: 0x24, 41: 0x35, 42: 0x33, 43: 0x30, 44: 0x31, 45: 0x1B, 46: 0x18, 47: 0x21, 48: 0x1E, 49: 0x2A,
        50: 0x2A, 51: 0x29, 52: 0x27, 53: 0x32, 54: 0x2B, 55: 0x2F, 56: 0x2C, 57: 0x39,
        58: 0x7A, 59: 0x78, 60: 0x63, 61: 0x76, 62: 0x60, 63: 0x61, 64: 0x62, 65: 0x64, 66: 0x65, 67: 0x6D,
        68: 0x67, 69: 0x6F,
        73: 0x72, 74: 0x73, 75: 0x74, 76: 0x75, 77: 0x77, 78: 0x79, 79: 0x7C, 80: 0x7B, 81: 0x7D, 82: 0x7E,
        83: 0x47, 84: 0x4B, 85: 0x43, 86: 0x4E, 87: 0x45, 88: 0x4C, 89: 0x53, 90: 0x54, 91: 0x55, 92: 0x56,
        93: 0x57, 94: 0x58, 95: 0x59, 96: 0x5B, 97: 0x5C, 98: 0x52, 99: 0x41, 100: 0x0A, 103: 0x51,
        104: 0x69, 105: 0x6B, 106: 0x71, 107: 0x6A, 108: 0x40, 109: 0x4F, 110: 0x50, 111: 0x5A,
        127: 0x4A, 128: 0x48, 129: 0x49, 135: 0x5E, 137: 0x5D, 144: 0x68, 145: 0x66,
        224: 0x3B, 225: 0x38, 226: 0x3A, 227: 0x37, 228: 0x3E, 229: 0x3C, 230: 0x3D, 231: 0x36,
    ]
}
