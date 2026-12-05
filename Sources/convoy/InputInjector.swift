import CoreGraphics
import Foundation

/// Plays a viewer's mouse and keyboard on this Mac, mapped onto the display being streamed.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var pressedButtons: Set<Int> = []
    var displayID: CGDirectDisplayID

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    func inject(_ event: InputEvent) {
        switch event.kind {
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

    /// Types text as keystrokes. The lock screen's password field refuses a paste but accepts typing.
    func type(_ text: String) {
        releaseModifiers()
        for character in text.prefix(512) {
            let units = Array(String(character).utf16)
            for keyDown in [true, false] {
                let key = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                key?.flags = []
                key?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                key?.post(tap: .cghidEventTap)
                usleep(2500)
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

    private func postMouse(_ event: InputEvent, type: CGEventType) {
        let bounds = CGDisplayBounds(displayID)
        let point = CGPoint(
            x: bounds.minX + min(max(event.x, 0), 1) * (bounds.width - 1),
            y: bounds.minY + min(max(event.y, 0), 1) * (bounds.height - 1))
        let mouse = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
            mouseButton: mouseButton(event.button))
        mouse?.setIntegerValueField(.mouseEventClickState, value: Int64(event.clickCount))
        mouse?.flags = CGEventFlags(rawValue: event.flags)
        mouse?.post(tap: .cghidEventTap)
    }
}
