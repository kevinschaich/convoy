import AppKit
import ApplicationServices

/// Sends every key to the server while a viewer window is in front, including shortcuts macOS would
/// otherwise keep for itself (⌘Tab, ⌘Space, ⌘Q). System shortcuts need Accessibility for this app on
/// the viewing Mac; without it, the window still passes on every key the app receives, such as ⌘C and ⌘V.
final class KeyboardGrab {
    static let shared = KeyboardGrab()

    /// Where keys go; nil when no viewer window is in front.
    var target: ((InputEvent) -> Void)?

    private var tap: CFMachPort?
    private var monitor: Any?
    private var askedForAccess = false
    /// False in a shortcut app, which works without the system-wide grab and so never asks for it.
    var asksForAccess = true
    /// True once keys are being taken system-wide; until then a viewer takes them from its window.
    var isActive: Bool { tap != nil }

    func start() {
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                guard let self, let target = self.target else { return event }
                target(KeyboardGrab.input(
                    type: event.type == .keyDown ? .keyDown : event.type == .keyUp ? .keyUp : .flagsChanged,
                    keyCode: Int(event.keyCode),
                    flags: UInt64(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)))
                return nil
            }
        }
        installTap()
    }

    private func installTap() {
        guard tap == nil else { return }
        if !AXIsProcessTrusted() {
            guard asksForAccess, !askedForAccess else { return }
            askedForAccess = true
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
            return
        }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let created = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask), callback: keyboardGrabCallback, userInfo: nil)
        guard let created else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: created, enable: true)
        tap = created
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard let target, NSApp.isActive else { return false }
        let kind: InputEvent.Kind = type == .keyDown ? .keyDown : type == .keyUp ? .keyUp : .flagsChanged
        let deviceIndependent = UInt64(NSEvent.ModifierFlags.deviceIndependentFlagsMask.rawValue)
        target(KeyboardGrab.input(
            type: kind, keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)),
            flags: event.flags.rawValue & deviceIndependent))
        return true
    }

    static func input(type: InputEvent.Kind, keyCode: Int, flags: UInt64) -> InputEvent {
        var input = InputEvent(kind: type)
        input.keyCode = keyCode
        input.flags = flags
        return input
    }
}

private func keyboardGrabCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    KeyboardGrab.shared.handle(type, event) ? nil : Unmanaged.passUnretained(event)
}
