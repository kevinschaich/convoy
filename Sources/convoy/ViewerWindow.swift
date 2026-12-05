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
final class ViewerWindowController: NSObject, NSWindowDelegate {
    let server: KnownServer
    let window: NSWindow
    var onClose: (() -> Void)?
    /// Set by the command line to print one line of numbers a second.

    private let videoView = VideoView(frame: NSRect(x: 0, y: 0, width: 1512, height: 945))
    private var connection: ViewerConnection?
    private var clipboard: ClipboardSync?
    private var settings: ViewerSettings
    private let settingsButton = NSButton(frame: NSRect(x: 0, y: 4, width: 30, height: 22))
    private var statsText = ""
    private let statsLabel = NSTextField(labelWithString: "")
    private var pacer: FramePacer?
    private let audio = AudioPlayer()
    private var takenOver = false
    private var screenChangeWork: DispatchWorkItem?
    private var stream: StreamDescription?
    private var status = "Connecting…"
    private let infoOverlay = StreamInfoOverlay()
    /// One choice for every viewer window, kept between launches.
    private var showsStreamInfo: Bool {
        get { UserDefaults.standard.bool(forKey: "showsStreamInfo") }
        set { UserDefaults.standard.set(newValue, forKey: "showsStreamInfo") }
    }

    init(server: KnownServer, settings override: ViewerSettings? = nil) {
        self.server = server
        self.settings = override ?? ViewerSettings.load(for: server.id)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1512, height: 945),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()

        window.title = server.name
        window.subtitle = status
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentView = videoView
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentMinSize = NSSize(width: 480, height: 300)
        window.setFrameAutosaveName("viewer.\(server.id)")
        if window.frame.width < 480 { window.center() }
        addTitlebarControls()
        videoView.addSubview(infoOverlay)
        NSLayoutConstraint.activate([
            infoOverlay.leadingAnchor.constraint(equalTo: videoView.leadingAnchor, constant: 20),
            infoOverlay.bottomAnchor.constraint(equalTo: videoView.bottomAnchor, constant: -20),
        ])
        infoOverlay.isHidden = !showsStreamInfo

        videoView.onInput = { [weak self] event in
            guard let self else { return }
            if self.takenOver {
                guard event.kind == .mouseDown else { return }
                self.takenOver = false
                self.status = "Connecting…"
                self.window.subtitle = self.status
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

    /// A dark, plain title bar: the server's name and one button that opens the settings menu.
    private func addTitlebarControls() {
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.titlebarSeparatorStyle = .none

        settingsButton.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Settings")
        settingsButton.isBordered = false
        settingsButton.contentTintColor = .secondaryLabelColor
        settingsButton.target = self
        settingsButton.action = #selector(showSettingsMenu)
        settingsButton.toolTip = "Display, scaling, quality and sound"
        settingsButton.autoresizingMask = [.minYMargin, .maxYMargin]
        settingsButton.frame.origin.x = 330
        // The numbers live in their own label: changing the window's subtitle every second re-lays-out
        // the whole title bar on the main thread.
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statsLabel.textColor = .secondaryLabelColor
        statsLabel.alignment = .right
        statsLabel.lineBreakMode = .byTruncatingHead
        statsLabel.frame = NSRect(x: 0, y: 7, width: 324, height: 16)
        statsLabel.autoresizingMask = [.minYMargin, .maxYMargin]
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 370, height: 30))
        holder.addSubview(statsLabel)
        holder.addSubview(settingsButton)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = holder
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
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
            displaySizes: display.sizes.filter(\.retina).map { [$0.pointWidth, $0.pointHeight] }, retina: size.retina)
    }

    // MARK: settings menu

    @objc private func showSettingsMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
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
        let info = NSMenuItem(title: "Show Stream Info", action: #selector(toggleStreamInfo), keyEquivalent: "")
        info.target = self
        info.state = showsStreamInfo ? .on : .off
        menu.addItem(info)
        if !statsText.isEmpty {
            menu.addItem(.separator())
            menu.addItem(header(statsText))
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: settingsButton.bounds.height + 4), in: settingsButton)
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

    @objc private func toggleStreamInfo() {
        showsStreamInfo.toggle()
        infoOverlay.isHidden = !showsStreamInfo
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
            self?.window.subtitle = ""
            self?.videoView.videoSize = CGSize(width: description.pixelWidth, height: description.pixelHeight)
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
            self.window.subtitle = self.status
            self.statsLabel.stringValue = ""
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
        connection.onStats = { [weak self] stats in self?.show(stats) }
        connection.onTakenOver = { [weak self] in
            guard let self else { return }
            self.takenOver = true
            self.status = "Another viewer took over — click to reconnect"
            self.window.subtitle = self.status
            self.clipboard?.stop()
            ViewerLog.write("\(self.server.name) | another viewer took over")
        }
        connection.onNotice = { [weak self] message in
            self?.status = message
            self?.window.subtitle = message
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
        case .connected(let hello):
            status = ""
            window.title = hello.name
            ServerDirectory.shared.remember(server.id)
            clipboard?.stop()
            clipboard?.start(sendCurrent: true)
        case .disconnected(let reason):
            status = "Disconnected: \(reason)"
            statsLabel.stringValue = ""
            clipboard?.stop()
        }
        window.subtitle = status
    }

    private func show(_ stats: ViewerConnection.Stats) {
        guard let stream, status.isEmpty else { return }
        let paced = pacer?.takeCounts() ?? (shown: 0, skipped: 0)
        let dropped = stats.serverDroppedFrames + stats.lostFrames
        statsText = String(
            format: "%d×%d · %.0f fps · %.0f Mbit/s · %d dropped", stream.pixelWidth, stream.pixelHeight,
            stats.framesPerSecond, stats.megabitsPerSecond, dropped)
            + (stats.pathName.isEmpty ? "" : " · \(stats.pathName)")
        statsLabel.stringValue = statsText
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

    func windowDidBecomeKey(_ notification: Notification) {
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
