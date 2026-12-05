import AppKit

/// An app on a server that a viewer window shows by itself.
struct PinnedApp: Equatable {
    var bundleID: String
    var name: String
}

/// Shortcuts in this Mac's Dock to apps on a server. Each is a small app of its own, with the remote
/// app's name and icon, that shows that one app in a window. Being its own app is what gives it its
/// own icon in the Dock and in ⌘Tab; inside, it is a copy of Convoy told what to open.
enum PinnedApps {
    /// What a shortcut app opens, read from its own Info.plist. Nil in Convoy itself.
    static let launch: (server: KnownServer, app: PinnedApp)? = {
        guard let information = Bundle.main.infoDictionary, let bundleID = information[Key.appBundleID] as? String,
            let serverID = information[Key.serverID] as? String
        else { return nil }
        let server = KnownServer(
            id: serverID, name: information[Key.serverName] as? String ?? "", addresses: information[Key.serverAddresses] as? [String] ?? [],
            remembered: true)
        return (server, PinnedApp(bundleID: bundleID, name: information[Key.appName] as? String ?? bundleID))
    }()

    private enum Key {
        static let serverID = "ConvoyServerID"
        static let serverName = "ConvoyServerName"
        static let serverAddresses = "ConvoyServerAddresses"
        static let appBundleID = "ConvoyAppBundleID"
        static let appName = "ConvoyAppName"
        static let build = "ConvoyBuild"
    }

    private static let convoyIdentifier = "com.kevinschaich.Convoy"

    /// Where the shortcuts are kept: ~/Applications/Convoy/<app> (<server>).app
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Convoy")
    }

    /// What a shortcut is called in the Dock and in ⌘Tab: the app, then its Mac.
    static func title(for app: PinnedApp, on server: KnownServer) -> String {
        "\(app.name) (\(server.name))"
    }

    static func shortcutURL(for app: PinnedApp, on server: KnownServer, in folder: URL = PinnedApps.folder) -> URL {
        folder.appendingPathComponent(fileName(title(for: app, on: server)) + ".app")
    }

    static func isPinned(_ app: PinnedApp, on server: KnownServer) -> Bool {
        FileManager.default.fileExists(atPath: shortcutURL(for: app, on: server).path)
    }

    /// The icon a shortcut carries, for a one-app window's title bar.
    static func icon(for app: PinnedApp, on server: KnownServer, in folder: URL = PinnedApps.folder) -> NSImage? {
        NSImage(contentsOf: shortcutURL(for: app, on: server, in: folder).appendingPathComponent("Contents/Resources/AppIcon.icns"))
    }

    /// Writes the shortcut app: a copy of Convoy's program, the icon, and what to open. Returns
    /// where it is, or nil if it could not be written. `icon` is used as given.
    @discardableResult
    static func writeShortcut(
        for app: PinnedApp, on server: KnownServer, icon: NSImage?, original: Data? = nil,
        convoy: URL = Bundle.main.bundleURL, in folder: URL = PinnedApps.folder
    ) -> URL? {
        let program = convoy.appendingPathComponent("Contents/MacOS/Convoy")
        let destination = shortcutURL(for: app, on: server, in: folder)
        // Built out of sight and moved into place whole and signed. macOS notes what an app is the
        // moment it appears, and one seen half-written is marked as unable to open.
        let bundle = folder.appendingPathComponent(".building-" + UUID().uuidString + ".app")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let resources = bundle.appendingPathComponent("Contents/Resources")
        let programs = bundle.appendingPathComponent("Contents/MacOS")
        var information: [String: Any] = [
            "CFBundleExecutable": "Convoy", "CFBundleName": title(for: app, on: server),
            "CFBundleDisplayName": title(for: app, on: server),
            "CFBundleIdentifier": convoyIdentifier + ".pinned." + identifierPart(server.id) + "." + identifierPart(app.bundleID),
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1", "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "15.0", "NSHighResolutionCapable": true,
            "NSLocalNetworkUsageDescription": "Convoy connects to your other Macs on this network.",
            "NSBonjourServices": [ServicePort.bonjourType],
            Key.serverID: server.id, Key.serverName: server.name, Key.serverAddresses: server.addresses,
            Key.appBundleID: app.bundleID, Key.appName: app.name, Key.build: buildStamp(of: program),
        ]
        do {
            try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: program, to: programs.appendingPathComponent("Convoy"))
            if let icon, writeIcon(icon, to: resources.appendingPathComponent("AppIcon.icns")) {
                information["CFBundleIconFile"] = "AppIcon"
            }
            // The app's own icon, kept so the badge can be drawn again differently later.
            try original?.write(to: resources.appendingPathComponent("Original.png"))
            let plist = try PropertyListSerialization.data(fromPropertyList: information, format: .xml, options: 0)
            try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        } catch {
            return nil
        }
        // The copied program was signed as part of Convoy; it has to be signed again as this app.
        guard run("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path]) else { return nil }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: bundle, to: destination)
        } catch {
            return nil
        }
        // Have macOS read the app afresh, so the Dock shows what is there now and not what it remembers.
        LSRegisterURL(destination as CFURL, true)
        return destination
    }

    /// Makes the shortcut and puts it in the Dock. Returns what went wrong, or nil.
    static func pin(_ app: PinnedApp, on server: KnownServer, icon: Data?) -> String? {
        let picture = icon.flatMap(NSImage.init(data:)).map { badged($0) }
        guard let shortcut = writeShortcut(for: app, on: server, icon: picture, original: icon) else {
            return "Could not write the shortcut in \(folder.path)"
        }
        return Dock.add(shortcut) ? nil : "The shortcut is in \(folder.path), but the Dock could not be changed"
    }

    static func unpin(_ app: PinnedApp, on server: KnownServer) {
        let shortcut = shortcutURL(for: app, on: server)
        Dock.remove(shortcut)
        try? FileManager.default.removeItem(at: shortcut)
    }

    /// Run when Convoy starts: brings every shortcut up to this version of Convoy, so a shortcut
    /// never talks to a server in an older way than Convoy itself does.
    static func refreshShortcuts(knownServers: [KnownServer], in folder: URL = PinnedApps.folder) {
        let program = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/Convoy")
        let stamp = buildStamp(of: program)
        for shortcut in shortcuts(in: folder) {
            let information = NSDictionary(contentsOf: shortcut.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
            guard let bundleID = information[Key.appBundleID] as? String, let serverID = information[Key.serverID] as? String
            else { continue }
            guard information[Key.build] as? String != stamp else { continue }
            let known = knownServers.first { $0.id == serverID }
            let server = KnownServer(
                id: serverID, name: information[Key.serverName] as? String ?? known?.name ?? "",
                addresses: known?.addresses ?? information[Key.serverAddresses] as? [String] ?? [], remembered: true)
            let resources = shortcut.appendingPathComponent("Contents/Resources")
            let original = try? Data(contentsOf: resources.appendingPathComponent("Original.png"))
            // Without the app's own icon the finished one is kept as it is.
            let icon = original.flatMap(NSImage.init(data:)).map { badged($0) }
                ?? NSImage(contentsOf: resources.appendingPathComponent("AppIcon.icns")).map(copy)
            writeShortcut(
                for: PinnedApp(bundleID: bundleID, name: information[Key.appName] as? String ?? bundleID), on: server,
                icon: icon, original: original, in: folder)
        }
    }

    private static func shortcuts(in folder: URL) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return contents.filter { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") }
    }

    /// The app's icon with Convoy's own icon in its upper-left corner, so a shortcut to an app on
    /// another Mac cannot be mistaken for the app on this one. Everything stays inside the rounded
    /// square macOS expects of an icon: anything outside it makes macOS shrink the icon onto a grey tile.
    static func badged(_ icon: NSImage, badge: NSImage = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)) -> NSImage {
        let side: CGFloat = 1024
        // macOS's icon grid: the rounded square is 824 points of a 1024-point canvas.
        let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
        let result = NSImage(size: NSSize(width: side, height: side))
        result.lockFocus()
        NSBezierPath(roundedRect: tile, xRadius: 186, yRadius: 186).addClip()
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        // The badge's own rounded square, set in from the corner so the icon's curve does not cut it.
        let badgeTile = NSRect(x: tile.minX + 44, y: tile.maxY - 44 - 330, width: 330, height: 330)
        let scale = badgeTile.width / tile.width
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.45)
        shadow.shadowBlurRadius = 22
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        shadow.set()
        badge.draw(in: NSRect(
            x: badgeTile.minX - tile.minX * scale, y: badgeTile.minY - tile.minY * scale, width: side * scale,
            height: side * scale))
        result.unlockFocus()
        return result
    }

    /// A picture that no longer depends on the file it was read from.
    private static func copy(_ icon: NSImage) -> NSImage {
        let side: CGFloat = 1024
        let result = NSImage(size: NSSize(width: side, height: side))
        result.lockFocus()
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        result.unlockFocus()
        return result
    }

    /// Writes an icon file with the sizes macOS asks for.
    private static func writeIcon(_ icon: NSImage, to file: URL) -> Bool {
        let iconset = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset")
        defer { try? FileManager.default.removeItem(at: iconset) }
        guard (try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)) != nil else { return false }
        for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
            let pixels = points * scale
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { return false }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
            NSGraphicsContext.restoreGraphicsState()
            let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
            guard let data = bitmap.representation(using: .png, properties: [:]),
                (try? data.write(to: iconset.appendingPathComponent(name))) != nil
            else { return false }
        }
        return run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", file.path])
    }

    /// Tells one build of Convoy's program from another: its size and when it was written.
    private static func buildStamp(of program: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: program.path)
        let size = attributes?[.size] as? Int ?? 0
        let written = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(Int(written))"
    }

    private static func run(_ tool: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static func fileName(_ text: String) -> String {
        text.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    private static func identifierPart(_ text: String) -> String {
        String(text.map { $0.isLetter || $0.isNumber || $0 == "." ? $0 : "-" })
    }
}

/// This Mac's Dock, as far as adding and removing one app goes.
enum Dock {
    private static let domain = "com.apple.dock" as CFString
    private static let key = "persistent-apps" as CFString

    /// The Dock's saved apps, or nil if they cannot be read; nothing is ever written in that case,
    /// so a failed read can never empty the Dock.
    private static func savedApps() -> [[String: Any]]? {
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue(key, domain) as? [[String: Any]]
    }

    private static func path(of entry: [String: Any]) -> String? {
        let file = (entry["tile-data"] as? [String: Any])?["file-data"] as? [String: Any]
        return (file?["_CFURLString"] as? String).flatMap { URL(string: $0)?.path ?? $0 }
    }

    private static func samePlace(_ entry: [String: Any], _ app: URL) -> Bool {
        guard let path = path(of: entry) else { return false }
        return URL(fileURLWithPath: path).standardizedFileURL.path == app.standardizedFileURL.path
    }

    static func add(_ app: URL) -> Bool {
        guard var apps = savedApps() else { return false }
        guard !apps.contains(where: { samePlace($0, app) }) else { return true }
        apps.append([
            "tile-type": "file-tile",
            "tile-data": ["file-data": ["_CFURLString": app.absoluteString, "_CFURLStringType": 15]],
        ])
        return save(apps)
    }

    /// `restarts` is false when another change, which will restart the Dock, follows at once.
    static func remove(_ app: URL, restarts: Bool = true) {
        guard let apps = savedApps() else { return }
        let kept = apps.filter { !samePlace($0, app) }
        if kept.count != apps.count { _ = save(kept, restarts: restarts) }
    }

    /// The Dock only reads its saved apps when it starts, so it is started again.
    private static func save(_ apps: [[String: Any]], restarts: Bool = true) -> Bool {
        CFPreferencesSetAppValue(key, apps as CFArray, domain)
        guard CFPreferencesAppSynchronize(domain) else { return false }
        guard restarts else { return true }
        let restart = Process()
        restart.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        restart.arguments = ["Dock"]
        try? restart.run()
        return true
    }
}
