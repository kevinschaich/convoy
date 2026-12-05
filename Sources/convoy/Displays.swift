import CVirtualDisplay
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// The identity every convoy virtual display carries, so one of ours can be told from any other display.
enum DisplayIdentity {
    static let vendorID: UInt32 = 0x4C4B
    static let productID: UInt32 = 0x5343
}

enum Displays {
    static func online() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// The window server adds and removes displays only while the displays are awake. On a Mac whose
    /// displays have gone to sleep it queues the change ("Deferred hotplugs cannot be processed in a
    /// non-wake state") and a released virtual display stays online until the next wake.
    static func wakeDisplays(reason: String) {
        var assertion: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity(reason as CFString, kIOPMUserActiveLocal, &assertion)
    }

    static func isOurs(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == DisplayIdentity.vendorID && CGDisplayModelNumber(id) == DisplayIdentity.productID
    }

    /// The stand-in display macOS shows on a Mac with no monitor (vendor 'unkn', model 'virt').
    static func isPlaceholder(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == 0x756E_6B6E && CGDisplayModelNumber(id) == 0x7669_7274
    }

    /// Has every monitor attached to this Mac (a KVM's included) show the same picture as `master`,
    /// so while a viewer is on, the desktop is that one display: no window can sit on a monitor the
    /// viewer cannot see. macOS's stand-in display on a Mac with nothing attached is left alone.
    static func mirrorMonitors(onto master: CGDirectDisplayID) {
        let monitors = online().filter { $0 != master && !isOurs($0) && !isPlaceholder($0) && CGDisplayMirrorsDisplay($0) != master }
        guard !monitors.isEmpty else { return }
        configureMirroring(monitors, onto: master)
    }

    /// Gives back each monitor showing `master`'s picture its own desktop.
    static func stopMirroring(onto master: CGDirectDisplayID) {
        let monitors = online().filter { CGDisplayMirrorsDisplay($0) == master }
        guard !monitors.isEmpty else { return }
        configureMirroring(monitors, onto: kCGNullDirectDisplay)
    }

    private static func configureMirroring(_ monitors: [CGDirectDisplayID], onto master: CGDirectDisplayID) {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success else { return }
        for monitor in monitors { CGConfigureDisplayMirrorOfDisplay(configuration, monitor, master) }
        if CGCompleteDisplayConfiguration(configuration, .forSession) != .success {
            FileHandle.standardError.write(Data("convoy: could not change display mirroring\n".utf8))
        }
    }

    /// True while this Mac shows its lock screen.
    static var isScreenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    static func pixelSize(_ id: CGDirectDisplayID) -> (width: Int, height: Int) {
        guard let mode = CGDisplayCopyDisplayMode(id) else { return (CGDisplayPixelsWide(id), CGDisplayPixelsHigh(id)) }
        return (mode.pixelWidth, mode.pixelHeight)
    }

    static func refreshHertz(_ id: CGDirectDisplayID) -> Double {
        let hertz = CGDisplayCopyDisplayMode(id)?.refreshRate ?? 0
        return hertz > 0 ? hertz : 60
    }

    /// Puts a display in the mode with exactly these point and pixel sizes. macOS does not reliably
    /// start a new Retina virtual display in its Retina mode: it sometimes picks the one-pixel-per-point
    /// mode of the same pixel size, where everything on screen is half the size.
    @discardableResult
    static func selectMode(
        _ id: CGDirectDisplayID, pointWidth: Int, pointHeight: Int, pixelWidth: Int, pixelHeight: Int,
        refreshHertz: Double
    ) -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
        guard let wanted = modes.first(where: {
            $0.width == pointWidth && $0.height == pointHeight && $0.pixelWidth == pixelWidth
                && $0.pixelHeight == pixelHeight && abs($0.refreshRate - refreshHertz) < 1
        }) else { return false }
        if let current = CGDisplayCopyDisplayMode(id), current.width == wanted.width, current.height == wanted.height,
            current.pixelWidth == wanted.pixelWidth, current.pixelHeight == wanted.pixelHeight
        {
            return true
        }
        var configuration: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&configuration)
        CGConfigureDisplayWithDisplayMode(configuration, id, wanted, nil)
        return CGCompleteDisplayConfiguration(configuration, .forSession) == .success
    }

    /// Polls until `condition` holds or the time is up.
    static func wait(seconds: Double, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }
}

/// The one virtual display a server may own, used when a viewer asks for a size the server has no monitor for.
/// Call from one serial queue. It never changes a display's mode after creating it: a mode change stops
/// macOS from removing the display when it is released.
enum VirtualScreen {
    /// A display to create: the sizes it offers, like a real monitor's list in Displays settings, and
    /// the one it should be in. Every offered size is Retina (drawn at twice its size in points).
    struct Shape: Equatable {
        /// Sizes in points to offer. The display is made big enough to draw the largest at Retina.
        var pointSizes: [[Int]]
        var refreshHertz: Int
        /// The size to be in, in points and in pixels (pixels are twice the points for Retina, or
        /// equal to them for a one-to-one mode such as a panel's native resolution).
        var pointWidth: Int
        var pointHeight: Int
        var pixelWidth: Int
        var pixelHeight: Int

        fileprivate var offersSameAs: (Shape) -> Bool {
            { other in other.pointSizes == pointSizes && other.refreshHertz == refreshHertz }
        }
    }

    private static var display: CGVirtualDisplay?
    private static var shape: Shape?

    static var displayID: CGDirectDisplayID? {
        guard let display, Displays.online().contains(display.displayID) else { return nil }
        return display.displayID
    }

    /// Returns the display for this shape. A display that already offers the same sizes is kept and
    /// only switched to the wanted one; otherwise it is replaced.
    static func ensure(_ wanted: Shape) -> CGDirectDisplayID? {
        if shape == wanted, let displayID { return displayID }
        if let current = shape, current.offersSameAs(wanted), let displayID, select(wanted, on: displayID) {
            shape = wanted
            return displayID
        }
        remove()
        Displays.wakeDisplays(reason: "convoy: add a virtual display")

        let maxPixelWidth = max(wanted.pixelWidth, (wanted.pointSizes.map { $0[0] }.max() ?? 0) * 2)
        let maxPixelHeight = max(wanted.pixelHeight, (wanted.pointSizes.map { $0[1] }.max() ?? 0) * 2)
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue(label: "convoy.virtual-display")
        descriptor.name = "Convoy"
        descriptor.maxPixelsWide = UInt32(maxPixelWidth)
        descriptor.maxPixelsHigh = UInt32(maxPixelHeight)
        let widthMillimeters = 600.0
        descriptor.sizeInMillimeters = CGSize(
            width: widthMillimeters, height: widthMillimeters * Double(maxPixelHeight) / Double(maxPixelWidth))
        descriptor.productID = DisplayIdentity.productID
        descriptor.vendorID = DisplayIdentity.vendorID
        descriptor.serialNum = 1

        guard let created = CGVirtualDisplay(descriptor: descriptor), created.displayID != 0 else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 1
        // Transfer function 1 makes this a high-dynamic-range display, which macOS draws with 10 bits
        // per colour. An ordinary virtual display is drawn with 8 and shows banding in dark gradients:
        // measured as 85 distinct dark levels against 340.
        settings.modes = wanted.pointSizes.map {
            CGVirtualDisplayMode(
                width: UInt32($0[0]), height: UInt32($0[1]), refreshRate: Double(wanted.refreshHertz),
                transferFunction: 1)
        }
        guard created.apply(settings) else { return nil }

        let id = created.displayID
        guard Displays.wait(seconds: 3, until: { Displays.online().contains(id) }) else { return nil }
        // macOS starts a new display in a mode of its own choosing and remembers a mode for each
        // display it has seen, so put it in the one that was asked for.
        guard select(wanted, on: id) else { return nil }
        display = created
        shape = wanted
        return id
    }

    private static func select(_ wanted: Shape, on id: CGDirectDisplayID) -> Bool {
        Displays.selectMode(
            id, pointWidth: wanted.pointWidth, pointHeight: wanted.pointHeight, pixelWidth: wanted.pixelWidth,
            pixelHeight: wanted.pixelHeight, refreshHertz: Double(wanted.refreshHertz))
        return Displays.wait(seconds: 2) {
            guard let mode = CGDisplayCopyDisplayMode(id) else { return false }
            return mode.width == wanted.pointWidth && mode.height == wanted.pointHeight
                && mode.pixelWidth == wanted.pixelWidth && mode.pixelHeight == wanted.pixelHeight
        }
    }

    /// Releases the display and waits for macOS to take it away.
    static func remove() {
        guard let id = display?.displayID else {
            flushLeftovers()
            return
        }
        Displays.stopMirroring(onto: id)
        // Dropping the last reference is what removes the display, so nothing here may keep one.
        display = nil
        shape = nil
        Displays.wakeDisplays(reason: "convoy: remove a virtual display")
        if !Displays.wait(seconds: 5, until: { !Displays.online().contains(id) }) {
            FileHandle.standardError.write(Data("convoy: display \(id) is still online after release\n".utf8))
        }
    }

    /// A display released while the displays were asleep stays queued for removal; a wake runs the queue.
    static func flushLeftovers() {
        guard display == nil, Displays.online().contains(where: Displays.isOurs) else { return }
        Displays.wakeDisplays(reason: "convoy: remove leftover virtual displays")
        _ = Displays.wait(seconds: 3) { !Displays.online().contains(where: Displays.isOurs) }
    }
}

/// Keeps the displays awake while someone is watching, so display changes are applied and frames keep coming.
final class DisplayAwake {
    private var assertion: IOPMAssertionID = 0
    private var held = false

    func hold() {
        guard !held else { return }
        held = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "convoy: a viewer is connected" as CFString, &assertion) == kIOReturnSuccess
        Displays.wakeDisplays(reason: "convoy: a viewer connected")
    }

    func release() {
        guard held else { return }
        IOPMAssertionRelease(assertion)
        held = false
    }
}
