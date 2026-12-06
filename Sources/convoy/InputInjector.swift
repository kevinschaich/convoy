import Carbon
import CoreGraphics
import Foundation

/// Plays a viewer's mouse and keyboard on this Mac, mapped onto the display being streamed.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var pressedButtons: Set<Int> = []
    /// True while the viewer is holding a mouse button down.
    var isPressing: Bool { !pressedButtons.isEmpty }
    var displayID: CGDirectDisplayID
    /// Set when the picture is one part of the desktop, in points from the main display's top-left:
    /// positions in the picture then fall inside it. Otherwise the picture is the whole display.
    var region: CGRect?

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    func inject(_ event: InputEvent) {
        switch event.kind {
        case .text:
            // Typing reads the keyboard layout, which is done on the main queue.
            guard let text = event.text else { return }
            DispatchQueue.main.async { self.typeAsKeys(text, pressingReturn: false) }
        case .mouseMove:
            postMouse(event, type: moveType())
        case .mouseDown:
            pressedButtons.insert(event.button)
            postMouse(event, type: [.leftMouseDown, .rightMouseDown, .otherMouseDown][min(event.button, 2)])
        case .mouseUp:
            pressedButtons.remove(event.button)
            postMouse(event, type: [.leftMouseUp, .rightMouseUp, .otherMouseUp][min(event.button, 2)])
        case .scroll:
            let scroll = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                wheel1: Int32(event.deltaY.rounded()), wheel2: Int32(event.deltaX.rounded()), wheel3: 0)
            scroll?.post(tap: .cghidEventTap)
        case .keyDown, .keyUp:
            let key = CGEvent(
                keyboardEventSource: source, virtualKey: CGKeyCode(event.keyCode), keyDown: event.kind == .keyDown)
            key?.flags = CGEventFlags(rawValue: event.flags)
            key?.post(tap: .cghidEventTap)
        case .flagsChanged:
            let key = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(event.keyCode), keyDown: true)
            key?.type = .flagsChanged
            key?.flags = CGEventFlags(rawValue: event.flags)
            key?.post(tap: .cghidEventTap)
        }
    }

    /// Types text the way a keyboard would, pressing the key for each character in this Mac's
    /// keyboard layout, with Shift or Option where it needs them. The lock screen's password field
    /// refuses a paste and may not take text that arrives without keys. A character the layout has no
    /// key for is sent as text. Call on the main queue, where the layout is read.
    func typeAsKeys(_ text: String, pressingReturn: Bool) {
        releaseModifiers()
        let keys = KeyboardLayoutKeys.current()
        for character in text.prefix(512) {
            guard let key = keys[character] else {
                type(String(character))
                continue
            }
            press(key.code, modifiers: key.modifiers)
        }
        if pressingReturn { press(36, modifiers: []) }
    }

    /// Presses and lets go of one key, holding down the given modifiers around it.
    private func press(_ code: CGKeyCode, modifiers: CGEventFlags) {
        let modifierKeys: [(flag: CGEventFlags, code: CGKeyCode)] = [(.maskShift, 56), (.maskAlternate, 58)]
        var held: CGEventFlags = []
        for modifier in modifierKeys where modifiers.contains(modifier.flag) {
            held.insert(modifier.flag)
            postFlags(modifier.code, held)
        }
        for keyDown in [true, false] {
            let key = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: keyDown)
            key?.flags = held
            key?.post(tap: .cghidEventTap)
            usleep(4000)
        }
        for modifier in modifierKeys.reversed() where modifiers.contains(modifier.flag) {
            held.remove(modifier.flag)
            postFlags(modifier.code, held)
        }
    }

    private func postFlags(_ code: CGKeyCode, _ flags: CGEventFlags) {
        let change = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        change?.type = .flagsChanged
        change?.flags = flags
        change?.post(tap: .cghidEventTap)
        usleep(3000)
    }

    /// Types text as characters, without pressing keys, at about 60 characters a second: faster,
    /// fields that react as they are typed into (Shortcuts' parameters, token fields) lose characters.
    func type(_ text: String) {
        releaseModifiers()
        for character in text.prefix(512) {
            let units = Array(String(character).utf16)
            for keyDown in [true, false] {
                let key = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                key?.flags = []
                key?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                key?.post(tap: .cghidEventTap)
                usleep(keyDown ? 4000 : 12000)
            }
        }
    }

    private func releaseModifiers() {
        let flags = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false)
        flags?.type = .flagsChanged
        flags?.flags = []
        flags?.post(tap: .cghidEventTap)
        usleep(15000)
    }

    /// Lets go of anything the viewer was holding when it went away.
    func releaseAll() {
        for button in pressedButtons {
            let release = CGEvent(
                mouseEventSource: source, mouseType: [.leftMouseUp, .rightMouseUp, .otherMouseUp][min(button, 2)],
                mouseCursorPosition: CGEvent(source: nil)?.location ?? .zero, mouseButton: mouseButton(button))
            release?.post(tap: .cghidEventTap)
        }
        pressedButtons.removeAll()
        releaseModifiers()
    }

    private func moveType() -> CGEventType {
        if pressedButtons.contains(0) { return .leftMouseDragged }
        if pressedButtons.contains(1) { return .rightMouseDragged }
        return pressedButtons.isEmpty ? .mouseMoved : .otherMouseDragged
    }

    private func mouseButton(_ button: Int) -> CGMouseButton {
        [.left, .right, .center][min(button, 2)]
    }

    /// Where on this Mac's desktop an event's position in the picture falls.
    func desktopPoint(_ event: InputEvent) -> CGPoint {
        let bounds = region ?? CGDisplayBounds(displayID)
        return CGPoint(
            x: bounds.minX + min(max(event.x, 0), 1) * (bounds.width - 1),
            y: bounds.minY + min(max(event.y, 0), 1) * (bounds.height - 1))
    }

    /// The app whose window is frontmost under an event's position, if any. A viewer that sees one
    /// app only must not click what it cannot see.
    func appUnder(_ event: InputEvent) -> pid_t? {
        let point = desktopPoint(event)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        for window in windows {
            guard let layer = window[kCGWindowLayer] as? Int, layer == 0,
                let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                frame.contains(point)
            else { continue }
            return window[kCGWindowOwnerPID] as? pid_t
        }
        return nil
    }

    private func postMouse(_ event: InputEvent, type: CGEventType) {
        let point = desktopPoint(event)
        let mouse = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
            mouseButton: mouseButton(event.button))
        mouse?.setIntegerValueField(.mouseEventClickState, value: Int64(event.clickCount))
        mouse?.flags = CGEventFlags(rawValue: event.flags)
        mouse?.post(tap: .cghidEventTap)
    }
}

/// Which key, with which modifiers, gives each character in this Mac's keyboard layout.
enum KeyboardLayoutKeys {
    struct Key {
        var code: CGKeyCode
        var modifiers: CGEventFlags
    }

    static func current() -> [Character: Key] {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let layoutPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return [:] }
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        var keys: [Character: Key] = [:]
        // Plain keys first, so a character on more than one key is typed the simplest way.
        let modifierSets: [(carbon: UInt32, flags: CGEventFlags)] = [
            (0, []), (UInt32(shiftKey >> 8), .maskShift), (UInt32(optionKey >> 8), .maskAlternate),
            (UInt32((shiftKey | optionKey) >> 8), [.maskShift, .maskAlternate]),
        ]
        layoutData.withUnsafeBytes { bytes in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for modifiers in modifierSets {
                for code in 0..<UInt16(128) {
                    var deadKeys: UInt32 = 0
                    var length = 0
                    var characters = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(
                        layout, code, UInt16(kUCKeyActionDown), modifiers.carbon, UInt32(LMGetKbdType()),
                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, characters.count, &length, &characters)
                    guard status == noErr, length == 1, let character = String(utf16CodeUnits: characters, count: length).first,
                        keys[character] == nil, !character.isWhitespace || character == " "
                    else { continue }
                    keys[character] = Key(code: CGKeyCode(code), modifiers: modifiers.flags)
                }
            }
        }
        return keys
    }
}
