import AppKit
import CoreMedia

/// One of this Mac's displays, as offered under Optimize For. The stream is made for it: its native
/// pixels, its refresh rate, and the same list of sizes macOS shows for it in Displays settings.
struct ViewerDisplay {
    struct Size: Equatable {
        var pointWidth: Int
        var pointHeight: Int
        /// False for the one-pixel-per-point entry, the display's native resolution.
        var retina: Bool

        var key: String { "\(pointWidth)x\(pointHeight)\(retina ? "" : "@1x")" }

        /// A size from its key, for one the display itself does not list (chosen on the server).
        init?(key: String) {
            let retina = !key.hasSuffix("@1x")
            let parts = key.replacingOccurrences(of: "@1x", with: "").split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2 else { return nil }
            self.init(pointWidth: parts[0], pointHeight: parts[1], retina: retina)
        }

        init(pointWidth: Int, pointHeight: Int, retina: Bool) {
            self.pointWidth = pointWidth
            self.pointHeight = pointHeight
            self.retina = retina
        }
    }

    var name: String
    var pixelWidth: Int
    var pixelHeight: Int
    var refreshHertz: Int
    /// Largest first: the native resolution, then every Retina size macOS lists for the display.
    var sizes: [Size]
    var defaultSize: Size
    /// The size this display is in right now.
    var currentSize: Size

    static func all() -> [ViewerDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            else { return nil }
            return ViewerDisplay(screen: screen, id: id)
        }
    }

    private init?(screen: NSScreen, id: CGDirectDisplayID) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = ((CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []).filter { $0.isUsableForDesktopGUI() }
        guard !modes.isEmpty else { return nil }

        // The native resolution is the one-to-one mode macOS flags as native, or else the most pixels on offer.
        let nativeFlag: UInt32 = 0x0200_0000
        let native = modes.first { $0.ioFlags & nativeFlag != 0 && $0.pixelWidth == $0.width }
            ?? modes.max { $0.pixelWidth < $1.pixelWidth }
        guard let native else { return nil }
        let aspect = Double(native.pixelWidth) / Double(native.pixelHeight)

        // Displays settings lists the Retina sizes of the display's own shape, down to about 640 points tall.
        var retina: [Size] = []
        for mode in modes.sorted(by: { $0.width > $1.width }) {
            let matchesShape = abs(Double(mode.width) / Double(mode.height) - aspect) < 0.01
            guard mode.pixelWidth == mode.width * 2, matchesShape, mode.height >= 640 else { continue }
            let size = Size(pointWidth: mode.width, pointHeight: mode.height, retina: true)
            if !retina.contains(size) { retina.append(size) }
        }
        guard !retina.isEmpty else { return nil }

        name = screen.localizedName
        pixelWidth = native.pixelWidth
        pixelHeight = native.pixelHeight
        refreshHertz = max(screen.maximumFramesPerSecond, 60)
        let offered = [Size(pointWidth: native.pixelWidth, pointHeight: native.pixelHeight, retina: false)] + retina
        let standard = retina.first { $0.pointWidth * 2 == native.pixelWidth } ?? retina[0]
        let current = CGDisplayCopyDisplayMode(id).map {
            Size(pointWidth: $0.width, pointHeight: $0.height, retina: $0.pixelWidth > $0.width)
        }
        sizes = offered
        defaultSize = standard
        currentSize = current.flatMap { offered.contains($0) ? $0 : nil } ?? standard
    }
}

/// What a viewer last chose for a server. The server keeps no settings of its own.
struct ViewerSettings {
    /// The chosen size for each display, by name, as "WIDTHxHEIGHT" in points. A display with no
    /// choice uses the size it is in on this Mac.
    var sizeKeys: [String: String] = [:]
    var quality = StreamQuality.lossless
    var playsSound = true

    static func load(for serverID: String) -> ViewerSettings {
        let defaults = UserDefaults.standard
        return ViewerSettings(
            sizeKeys: defaults.dictionary(forKey: "sizes.\(serverID)") as? [String: String] ?? [:],
            quality: defaults.string(forKey: "quality.\(serverID)").flatMap(StreamQuality.init(rawValue:)) ?? .lossless,
            playsSound: defaults.object(forKey: "sound.\(serverID)") as? Bool ?? true)
    }

    func save(for serverID: String) {
        let defaults = UserDefaults.standard
        defaults.set(sizeKeys, forKey: "sizes.\(serverID)")
        defaults.set(quality.rawValue, forKey: "quality.\(serverID)")
        defaults.set(playsSound, forKey: "sound.\(serverID)")
    }

    /// What the connection to a server carried when it was last measured, in megabits a second,
    /// kept separately for wired and Wi-Fi.
    static func linkSpeed(for serverID: String, path: String) -> Double? {
        let value = UserDefaults.standard.double(forKey: "linkSpeed.\(serverID).\(path)")
        return value > 0 ? value : nil
    }

    static func saveLinkSpeed(_ megabitsPerSecond: Double, for serverID: String, path: String) {
        UserDefaults.standard.set(megabitsPerSecond, forKey: "linkSpeed.\(serverID).\(path)")
    }
}

/// A window onto one server. Its settings are in the title bar's menu: which of this Mac's displays to
/// optimize for, the scaling that display offers, quality and sound.
final class ViewerWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    let server: KnownServer
    /// Set for a window that shows one app on the server instead of its whole screen.
    let app: PinnedApp?
    let window: NSWindow
    /// The app in front on the server, as last reported, with its icon.
    private var frontApp: RemoteApp?
    /// Whether the server last said its screen is locked.
    private var serverLocked = false
    /// For a one-app window: the size last asked of the app, in pixels of the picture.
    private var wantedAppPixels: (width: Int, height: Int)?
    var onClose: (() -> Void)?
    /// Set by the command line to print one line of numbers a second.

    private let videoView = VideoView(frame: NSRect(x: 0, y: 0, width: 1512, height: 945))
    private var connection: ViewerConnection?
    private var clipboard: ClipboardSync?
    private var settings: ViewerSettings
    private let settingsMenu = NSMenu()
    private var statsText = ""
    private var pacer: FramePacer?
    private let audio = AudioPlayer()
    private var takenOver = false
    private var screenChangeWork: DispatchWorkItem?
    private var stream: StreamDescription?
    /// What is going on when there is no picture; empty while the stream runs.
    private var status = "Connecting…" {
        didSet { window.subtitle = shownSubtitle }
    }
    /// The server's name as it gave it, shown under an app's name in a one-app window.
    private var hostName: String
    private var shownSubtitle: String {
        // With nothing to report, the second line is the stream's numbers, after the Mac's name in a
        // one-app window.
        guard status.isEmpty else { return status }
        return app == nil ? statsText : [hostName, statsText].filter { !$0.isEmpty }.joined(separator: " • ")
    }
    private let infoOverlay = StreamInfoOverlay()
    /// One choice for every viewer window, kept between launches.
    private var showsStreamInfo: Bool {
        get { UserDefaults.standard.bool(forKey: "showsStreamInfo") }
        set { UserDefaults.standard.set(newValue, forKey: "showsStreamInfo") }
    }

    init(server: KnownServer, app: PinnedApp? = nil, settings override: ViewerSettings? = nil) {
        self.server = server
        self.app = app
        self.hostName = server.name
        self.settings = override ?? ViewerSettings.load(for: server.id)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1512, height: 945),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()

        window.title = app?.name ?? server.name
        window.subtitle = shownSubtitle
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentView = videoView
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary]
        if app == nil {
            window.contentMinSize = NSSize(width: 480, height: 300)
            window.setFrameAutosaveName("viewer.\(server.id)")
            if window.frame.width < 480 { window.center() }
        } else {
            // A one-app window takes the app's own size once the picture arrives.
            window.contentMinSize = NSSize(width: 160, height: 120)
            window.setContentSize(NSSize(width: 640, height: 400))
            window.center()
        }
        addTitlebarControls()
        videoView.addSubview(infoOverlay)
        NSLayoutConstraint.activate([
            infoOverlay.leadingAnchor.constraint(equalTo: videoView.leadingAnchor, constant: 20),
            infoOverlay.bottomAnchor.constraint(equalTo: videoView.bottomAnchor, constant: -20),
        ])
        infoOverlay.isHidden = !showsStreamInfo
        fitInfoOverlay()

        videoView.onFileDrag = { [weak self] drag in
            guard let self, let connection = self.connection, !self.takenOver else { return }
            switch drag {
            case .entered(let id, let files, let x, let y):
                connection.send(FileHover(dropID: id, phase: .entered, names: files.map(\.lastPathComponent), x: x, y: y))
            case .moved(let id, let x, let y):
                connection.send(FileHover(dropID: id, phase: .moved, x: x, y: y))
            case .left(let id):
                connection.send(FileHover(dropID: id, phase: .left, x: 0, y: 0))
            case .dropped(let id, let files, let x, let y):
                if self.status.isEmpty {
                    self.status = files.count == 1 ? "Sending \(files[0].lastPathComponent)…" : "Sending \(files.count) files…"
                }
                connection.sendFiles(files, dropID: id, x: x, y: y) { [weak self] in
                    guard let self, self.status.hasPrefix("Sending ") else { return }
                    self.status = ""
                }
            }
        }
        videoView.onInput = { [weak self] event in
            guard let self else { return }
            if self.takenOver {
                guard event.kind == .mouseDown else { return }
                self.takenOver = false
                self.status = "Connecting…"
                self.connection?.reconnect()
                return
            }
            self.connection?.send(event)
        }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(videoView)
        KeyboardGrab.shared.start()
        connect()
    }

    /// A unified title bar, as in Apple's own apps: an icon and the name on the left with the status
    /// or the stream's numbers under it, and on the right the stream info switch and the settings menu.
    private func addTitlebarControls() {
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified

        settingsMenu.autoenablesItems = false
        settingsMenu.delegate = self
        let toolbar = NSToolbar(identifier: "convoy.viewer")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
    }

    private static let iconItem = NSToolbarItem.Identifier("convoy.icon")
    private static let infoItem = NSToolbarItem.Identifier("convoy.info")
    private static let lockItem = NSToolbarItem.Identifier("convoy.lock")
    /// Shown while the connection is up, which is always encrypted.
    private var lockToolbarItem: NSToolbarItem?
    private static let settingsItem = NSToolbarItem.Identifier("convoy.settings")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [ViewerWindowController.iconItem, .flexibleSpace, ViewerWindowController.lockItem, ViewerWindowController.infoItem,
         ViewerWindowController.settingsItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch identifier {
        case ViewerWindowController.iconItem:
            // Beside the name: the app's own icon for a one-app window, a display for a whole screen.
            let item = NSToolbarItem(itemIdentifier: identifier)
            let picture = NSImageView()
            picture.image = titleIcon
            picture.imageScaling = .scaleProportionallyUpOrDown
            picture.contentTintColor = .secondaryLabelColor
            picture.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                picture.widthAnchor.constraint(equalToConstant: 24), picture.heightAnchor.constraint(equalToConstant: 24),
            ])
            item.view = picture
            item.isNavigational = true
            return item
        case ViewerWindowController.lockItem:
            let item = NSToolbarItem(itemIdentifier: identifier)
            let picture = NSImageView()
            picture.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Encrypted")
            picture.contentTintColor = .secondaryLabelColor
            picture.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            item.view = picture
            item.label = "Encrypted"
            item.toolTip = "Encrypted with TLS 1.3"
            item.isHidden = true
            lockToolbarItem = item
            return item
        case ViewerWindowController.infoItem:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Stream Info")
            item.label = "Stream Info"
            item.toolTip = "Show or hide the stream's numbers over the picture"
            item.target = self
            item.action = #selector(toggleStreamInfo)
            item.isBordered = true
            return item
        case ViewerWindowController.settingsItem:
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Settings")
            item.label = "Settings"
            item.toolTip = "Display, scaling, quality and sound"
            item.menu = settingsMenu
            item.showsIndicator = false
            item.visibilityPriority = .high
            return item
        default:
            return nil
        }
    }

    private var titleIcon: NSImage? {
        if let app {
            return PinnedApps.icon(for: app, on: server) ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: app.name)
        }
        return NSImage(systemSymbolName: "display", accessibilityDescription: "Screen")
    }

    // MARK: what to ask for

    /// The display the stream is made for: the one this window is on, windowed or full screen.
    private var chosenDisplay: ViewerDisplay? {
        let displays = ViewerDisplay.all()
        return displays.first { $0.name == window.screen?.localizedName } ?? displays.first
    }

    /// The size chosen for a display: one from its own list, or one picked on the server that the
    /// list does not have, or else the size the display is in on this Mac.
    private func chosenSize(on display: ViewerDisplay) -> ViewerDisplay.Size {
        guard let key = settings.sizeKeys[display.name] else { return display.currentSize }
        return display.sizes.first { $0.key == key } ?? ViewerDisplay.Size(key: key) ?? display.currentSize
    }

    private var request: StreamRequest {
        guard let display = chosenDisplay else {
            // No display to read: the server shows its own display as it is.
            return StreamRequest(
                mode: .display, pixelWidth: 0, pixelHeight: 0, framesPerSecond: 60, audio: settings.playsSound,
                quality: settings.quality)
        }
        let size = chosenSize(on: display)
        return StreamRequest(
            mode: .display, pixelWidth: display.pixelWidth, pixelHeight: display.pixelHeight,
            framesPerSecond: display.refreshHertz, audio: settings.playsSound, pointWidth: size.pointWidth,
            pointHeight: size.pointHeight, quality: settings.quality,
            displaySizes: display.sizes.filter(\.retina).map { [$0.pointWidth, $0.pointHeight] }, retina: size.retina,
            appBundleID: app?.bundleID, appPixelWidth: wantedAppPixels?.width, appPixelHeight: wantedAppPixels?.height)
    }

    // MARK: settings menu

    /// The settings menu is made afresh each time it opens, so it always shows the present choices.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === settingsMenu else { return }
        menu.removeAllItems()
        let chosen = chosenDisplay

        // Chosen automatically: the display this window is on. Shown so it is clear what the picture
        // is being made for.
        menu.addItem(header("Optimized For"))
        for display in ViewerDisplay.all() {
            let item = NSMenuItem(
                title: "\(display.name)  (\(display.pixelWidth) × \(display.pixelHeight), \(display.refreshHertz) Hz)",
                action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.state = display.name == chosen?.name ? .on : .off
            menu.addItem(item)
        }

        if let chosen {
            menu.addItem(.separator())
            menu.addItem(header("Scaling"))
            let current = chosenSize(on: chosen)
            var listed = chosen.sizes
            if !listed.contains(current) { listed.insert(current, at: 0) }
            for size in listed {
                let item = NSMenuItem(
                    title: "\(size.pointWidth) × \(size.pointHeight)\(size == chosen.defaultSize ? "  (Default)" : "")",
                    action: #selector(chooseSize(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = size.key
                item.state = size == current ? .on : .off
                menu.addItem(item)
            }

            menu.addItem(.separator())
            let path = connection?.pathName ?? ""
            let ceiling = ViewerSettings.linkSpeed(for: server.id, path: path)
            menu.addItem(header(ceiling.map { String(format: "Quality (connection carries %.0f Mbit/s)", $0) } ?? "Quality"))
            for quality in StreamQuality.allCases {
                let detail = quality.targetMegabitsPerSecond.map { "\($0) Mbit/s" }
                    ?? (ceiling.map { String(format: "up to %.0f Mbit/s", $0) } ?? "every pixel exact")
                let item = NSMenuItem(
                    title: "\(quality.label)  (\(detail))", action: #selector(chooseQuality(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = quality.rawValue
                item.state = quality == settings.quality ? .on : .off
                // A target the connection cannot carry is not offered.
                if let target = quality.targetMegabitsPerSecond, let ceiling, Double(target) > ceiling { item.isEnabled = false }
                menu.addItem(item)
            }
            let measure = NSMenuItem(title: "Measure Connection Again", action: #selector(measureAgain), keyEquivalent: "")
            measure.target = self
            menu.addItem(measure)
        }

        menu.addItem(.separator())
        let sound = NSMenuItem(title: "Play Sound", action: #selector(toggleSound), keyEquivalent: "")
        sound.target = self
        sound.state = settings.playsSound ? .on : .off
        menu.addItem(sound)
        if app == nil {
            let remember = NSMenuItem(
                title: "Remember Password for \(hostName)", action: #selector(toggleRememberPassword), keyEquivalent: "")
            remember.target = self
            remember.state = SavedPasswords.has(server.id) ? .on : .off
            menu.addItem(remember)
        }
        if app == nil, let frontApp {
            let pinned = PinnedApp(bundleID: frontApp.bundleID, name: frontApp.name)
            let pin = NSMenuItem(title: "Pin \(frontApp.name) to Dock", action: #selector(togglePin), keyEquivalent: "")
            pin.target = self
            pin.state = PinnedApps.isPinned(pinned, on: server) ? .on : .off
            menu.addItem(pin)
        }
        let info = NSMenuItem(title: "Show Stream Info", action: #selector(toggleStreamInfo), keyEquivalent: "")
        info.target = self
        info.state = showsStreamInfo ? .on : .off
        menu.addItem(info)
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func measureAgain() {
        connection?.measureSpeed()
    }

    @objc private func chooseSize(_ item: NSMenuItem) {
        guard let display = chosenDisplay, let key = item.representedObject as? String else { return }
        settings.sizeKeys[display.name] = key
        applySettings()
    }

    @objc private func chooseQuality(_ item: NSMenuItem) {
        settings.quality = (item.representedObject as? String).flatMap(StreamQuality.init(rawValue:)) ?? .lossless
        applySettings()
    }

    @objc private func toggleSound() {
        settings.playsSound.toggle()
        audio.isMuted = !settings.playsSound
        if !settings.playsSound { audio.stop() }
        applySettings()
    }

    /// Puts a shortcut to the server's front app in this Mac's Dock, or takes it out again.
    @objc private func togglePin() {
        guard let frontApp else { return }
        let pinned = PinnedApp(bundleID: frontApp.bundleID, name: frontApp.name)
        if PinnedApps.isPinned(pinned, on: server) {
            PinnedApps.unpin(pinned, on: server)
        } else if let problem = PinnedApps.pin(pinned, on: server, icon: frontApp.iconPNG) {
            status = problem
        }
        window.makeFirstResponder(videoView)
    }

    /// Turned on, asks once for the server's login password and keeps it in the keychain; from then
    /// on it is typed at the server's lock screen whenever that is showing. Turned off, it is deleted.
    @objc private func toggleRememberPassword() {
        guard !SavedPasswords.has(server.id) else {
            SavedPasswords.remove(for: server.id)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Remember the login password for \(hostName)?"
        alert.informativeText = "Convoy will type it at \(hostName)'s lock screen for you, so you don't have to log in each "
            + "time. It is kept in this Mac's keychain, and sent to \(hostName) over Convoy's encrypted connection when its "
            + "screen is locked."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "Password for \(hostName)"
        alert.accessoryView = field
        alert.addButton(withTitle: "Remember")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        // Keys go to the password field, not to the server.
        KeyboardGrab.shared.target = nil
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
            let password = field.stringValue
            guard SavedPasswords.save(password, for: self.server.id, serverName: self.hostName) else {
                self.status = "The password could not be saved in the keychain"
                return
            }
            if self.serverLocked { self.connection?.unlock(with: password) }
        }
    }

    @objc private func toggleStreamInfo() {
        showsStreamInfo.toggle()
        infoOverlay.isHidden = !showsStreamInfo
        fitInfoOverlay()
        window.makeFirstResponder(videoView)
    }

    private func applySettings() {
        settings.save(for: server.id)
        connection?.configure(request)
        window.makeFirstResponder(videoView)
    }

    private func connect() {
        let id = server.id
        let fixed = server.addresses.compactMap(ServerDirectory.endpoint)
        let connection = ViewerConnection(request: request) {
            let known = DispatchQueue.main.sync { ServerDirectory.shared.endpoints(for: id) }
            return known.isEmpty ? fixed : known
        }
        connection.trustedCertificate = { DispatchQueue.main.sync { ServerDirectory.shared.trustedCertificate(for: id) } }
        connection.onCertificate = { [weak self] certificate in
            ServerDirectory.shared.trust(certificate, for: id)
            // The server's certificate was checked, so this connection is encrypted.
            self?.lockToolbarItem?.isHidden = false
        }
        let pacer: FramePacer
        if videoView.useMetalRenderer(), let renderer = videoView.metalRenderer {
            pacer = FramePacer { [weak renderer] image in renderer?.render(image) }
        } else {
            let fallback = videoView.displayLayer.sampleBufferRenderer
            var format: CMFormatDescription?
            pacer = FramePacer { image in FramePresenter.show(image, on: fallback, format: &format) }
        }
        pacer.start(in: videoView)
        connection.onImage = { [weak pacer] image in pacer?.push(image) }
        self.pacer = pacer
        connection.onState = { [weak self] state in self?.stateChanged(state) }
        connection.onStream = { [weak self] description in
            self?.stream = description
            self?.status = ""
            self?.videoView.videoSize = CGSize(width: description.pixelWidth, height: description.pixelHeight)
            self?.fitWindowToApp(description)
        }
        audio.isMuted = !settings.playsSound
        connection.onAudio = { [weak audio] data in audio?.play(data) }
        let serverID = server.id
        connection.shouldMeasureSpeed = { path in ViewerSettings.linkSpeed(for: serverID, path: path) == nil }
        connection.onSpeed = { [weak self] rate, path, finished in
            guard let self else { return }
            if finished {
                ViewerSettings.saveLinkSpeed(rate, for: serverID, path: path)
                ViewerLog.write("\(self.server.name) | connection speed over \(path): \(Int(rate)) Mbit/s")
            }
            self.status = String(
                format: finished ? "Connection carries %.0f Mbit/s over %@" : "Measuring connection… %.0f Mbit/s over %@",
                rate, path)
        }
        connection.onDisplayChanged = { [weak self] change in
            // Someone picked a size in the server's own Displays settings: take it as the choice here too.
            guard let self, let display = self.chosenDisplay else { return }
            let size = ViewerDisplay.Size(pointWidth: change.pointWidth, pointHeight: change.pointHeight, retina: change.retina)
            self.settings.sizeKeys[display.name] = size.key
            self.settings.save(for: self.server.id)
            self.connection?.remember(self.request)
            ViewerLog.write("\(self.server.name) | scaling changed on the server to \(size.key)")
        }
        connection.onFrontApp = { [weak self] app in self?.frontApp = app }
        connection.onDragOffer = { [weak self] files in self?.videoView.remoteDrag = files }
        connection.onLockState = { [weak self, weak connection] locked in
            guard let self else { return }
            self.serverLocked = locked
            if !locked, self.status.hasPrefix("The saved password") { self.status = "" }
            guard locked, self.app == nil, let password = SavedPasswords.password(for: self.server.id) else { return }
            connection?.unlock(with: password)
        }
        videoView.onFetch = { [weak self, weak connection] file, destination, finished in
            DispatchQueue.main.async {
                if self?.status.isEmpty == true { self?.status = "Receiving \(file.name)…" }
            }
            guard let connection else {
                finished(false)
                return
            }
            connection.fetch(file, to: destination) { arrived in
                DispatchQueue.main.async {
                    if self?.status.hasPrefix("Receiving ") == true { self?.status = "" }
                }
                finished(arrived)
            }
        }
        videoView.onDragOutBegan = { [weak connection] in
            // The files are now being dragged here, so the drag on the server is called off, as a
            // person would with Escape, and the button it thinks is held is let go.
            var escape = InputEvent(kind: .keyDown)
            escape.keyCode = 53
            connection?.send(escape)
            escape.kind = .keyUp
            connection?.send(escape)
            connection?.send(InputEvent(kind: .mouseUp))
        }
        connection.onStats = { [weak self] stats in self?.show(stats) }
        connection.onTakenOver = { [weak self] in
            guard let self else { return }
            self.takenOver = true
            self.status = "Another viewer took over — click to reconnect"
            self.clipboard?.stop()
            ViewerLog.write("\(self.server.name) | another viewer took over")
        }
        connection.onNotice = { [weak self] message in
            self?.status = message
        }
        let name = server.name
        let clipboard = ClipboardSync { [weak connection] data in
            ViewerLog.write("\(name) | clipboard sent to the server: \(data.count) bytes")
            connection?.sendClipboard(data)
        }
        connection.onClipboard = { [weak clipboard] data in
            ViewerLog.write("\(name) | clipboard received from the server: \(data.count) bytes")
            clipboard?.receive(data)
        }
        self.clipboard = clipboard
        self.connection = connection
        connection.start()
    }

    private func stateChanged(_ state: ViewerConnection.State) {
        switch state {
        case .connecting:
            status = "Connecting…"
            lockToolbarItem?.isHidden = true
        case .connected(let hello):
            status = ""
            hostName = hello.name
            window.title = app?.name ?? hello.name
            ServerDirectory.shared.remember(server.id)
            clipboard?.stop()
            clipboard?.start(sendCurrent: true)
        case .disconnected(let reason):
            lockToolbarItem?.isHidden = true
            status = "Disconnected: \(reason)"
            clipboard?.stop()
        }
    }

    private func show(_ stats: ViewerConnection.Stats) {
        guard let stream, status.isEmpty else { return }
        let paced = pacer?.takeCounts() ?? (shown: 0, skipped: 0)
        let dropped = stats.serverDroppedFrames + stats.lostFrames
        statsText = String(
            format: "%d×%d · %.0f fps · %.0f Mbit/s · %d dropped", stream.pixelWidth, stream.pixelHeight,
            stats.framesPerSecond, stats.megabitsPerSecond, dropped)
            + (stats.pathName.isEmpty ? "" : " · \(stats.pathName)")
        window.subtitle = shownSubtitle
        infoOverlay.show(
            pixelWidth: stream.pixelWidth, pixelHeight: stream.pixelHeight, framesPerSecond: stats.framesPerSecond,
            megabitsPerSecond: stats.megabitsPerSecond, bitsPerColor: stream.bitsPerColor,
            highDynamicRange: stream.highDynamicRange, droppedFrames: dropped)

        let line = String(
            format: "%@ | shown %d, skipped late %d | delay %.0f ms | display %.0f Hz%@ | encode %.1f ms | decode %.1f ms"
                + " | longest gap: capture %.0f ms, arrival %.0f ms | stutters: capture %d, arrival %d"
                + " | server skipped %d | lost %d",
            statsText, paced.shown, paced.skipped, stats.latencyMilliseconds, stream.displayRefreshHertz,
            stream.usesVirtualDisplay ? " virtual" : "", stats.encodeMilliseconds, stats.decodeMilliseconds,
            stats.longestCaptureGapMilliseconds, stats.longestArrivalGapMilliseconds, stats.captureStutters,
            stats.arrivalStutters, stats.serverDroppedFrames, stats.lostFrames)
        ViewerLog.write("\(server.name) | \(line)")
    }

    // MARK: window

    /// Moving the window to another display re-makes the picture for that display.
    func windowDidChangeScreen(_ notification: Notification) {
        screenChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.connection?.configure(self.request)
        }
        screenChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// A one-app window is the size of the app's window on the server, pixel for pixel, kept on
    /// screen and with its top-left corner where it was.
    private func fitWindowToApp(_ description: StreamDescription) {
        guard app != nil, !window.styleMask.contains(.fullScreen) else { return }
        let scale = window.backingScaleFactor
        var content = NSSize(width: CGFloat(description.pixelWidth) / scale, height: CGFloat(description.pixelHeight) / scale)
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            let chrome = window.frame.height - window.contentLayoutRect.height
            let fit = min(1, visible.width / content.width, (visible.height - chrome) / content.height)
            content = NSSize(width: content.width * fit, height: content.height * fit)
        }
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        window.setContentSize(content)
        window.setFrameTopLeftPoint(topLeft)
    }

    /// Resizing a one-app window asks the server to resize the app to match.
    func windowDidEndLiveResize(_ notification: Notification) {
        guard app != nil else { return }
        let scale = window.backingScaleFactor
        let size = videoView.bounds.size
        wantedAppPixels = (Int(size.width * scale) & ~1, Int(size.height * scale) & ~1)
        connection?.configure(request)
    }

    /// A narrow window shows fewer of the stream info panel's readings rather than cutting it off.
    private func fitInfoOverlay() {
        guard !infoOverlay.isHidden else { return }
        infoOverlay.fit(in: videoView.bounds.width - 40)
    }

    /// In full screen the title bar hides with the menu bar and comes back when the pointer goes to
    /// the top of the screen, so the picture has the whole screen and keeps its shape.
    func window(
        _ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        [.fullScreen, .autoHideMenuBar, .autoHideToolbar]
    }

    func windowDidResize(_ notification: Notification) {
        fitInfoOverlay()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Coming to a one-app window brings its app to the front on the server too, so the keyboard
        // and clicks reach it even with other apps open there.
        if app != nil { connection?.activateApp() }
        KeyboardGrab.shared.target = { [weak self] event in self?.connection?.send(event) }
    }

    func windowDidResignKey(_ notification: Notification) {
        KeyboardGrab.shared.target = nil
    }

    func windowWillClose(_ notification: Notification) {
        KeyboardGrab.shared.target = nil
        clipboard?.stop()
        audio.stop()
        pacer?.stop()
        connection?.stop()
        connection = nil
        onClose?()
    }
}

/// One line a second per open viewer, in ~/Library/Logs/Convoy.log, so a choppy session can be
/// looked at afterwards. Started fresh on each launch.
enum ViewerLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Convoy.log")
    private static let handle: FileHandle? = {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }()
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func write(_ line: String) {
        handle?.write(Data("\(clock.string(from: Date())) \(line)\n".utf8))
    }
}
