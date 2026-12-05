import AppKit
import ApplicationServices

/// One window of an app on this Mac: which it is and where it sits on the desktop, in points from
/// the top-left of the main display.
struct AppWindow: Equatable {
    var id: CGWindowID
    var processID: pid_t
    var frame: CGRect
}

enum AppWindows {
    /// The frontmost ordinary window of an app, if it has one on screen.
    static func frontWindow(ofBundleID bundleID: String) -> AppWindow? {
        let processes = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        guard !processes.isEmpty else { return nil }
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        return listed.lazy.compactMap(window).first { processes.contains($0.processID) }
    }

    /// The same window as it is now, or nil once it has closed.
    static func current(_ window: AppWindow) -> AppWindow? {
        let listed = CGWindowListCopyWindowInfo([.optionIncludingWindow], window.id) as? [[CFString: Any]] ?? []
        return listed.compactMap(self.window).first { $0.id == window.id }
    }

    /// Asks the app to make its window this size, as dragging its corner would. The app may refuse
    /// or pick a nearby size it allows. Needs Accessibility permission.
    @discardableResult
    static func resize(_ window: AppWindow, to size: CGSize) -> Bool {
        let app = AXUIElementCreateApplication(window.processID)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
            let windows = value as? [AXUIElement]
        else { return false }
        // Accessibility has no window numbers: the window is the one at the same place and size.
        guard let match = windows.first(where: { frame(of: $0).map { near($0, window.frame) } ?? false }) else { return false }
        var wanted = size
        guard let axSize = AXValueCreate(.cgSize, &wanted) else { return false }
        return AXUIElementSetAttributeValue(match, kAXSizeAttribute as CFString, axSize) == .success
    }

    private static func window(_ entry: [CFString: Any]) -> AppWindow? {
        guard let layer = entry[kCGWindowLayer] as? Int, layer == 0, let number = entry[kCGWindowNumber] as? Int,
            let processID = entry[kCGWindowOwnerPID] as? pid_t,
            let frame = (entry[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
            frame.width >= 64, frame.height >= 64
        else { return nil }
        return AppWindow(id: CGWindowID(number), processID: processID, frame: frame)
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
            AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
            let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        // The type was checked on the line above.
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }

    private static func near(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) < 3 && abs(first.minY - second.minY) < 3 && abs(first.width - second.width) < 3
            && abs(first.height - second.height) < 3
    }
}
