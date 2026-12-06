import AppKit
import CoreMedia

/// This Mac's displays, as offered under Optimized For, with the sizes macOS shows for each in Displays
/// settings.
extension ViewerDisplay {
    static func all() -> [ViewerDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            else { return nil }
            return ViewerDisplay(screen: screen, id: id)
        }
    }

    fileprivate init?(screen: NSScreen, id: CGDirectDisplayID) {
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
        var retina: [DisplaySize] = []
        for mode in modes.sorted(by: { $0.width > $1.width }) {
            let matchesShape = abs(Double(mode.width) / Double(mode.height) - aspect) < 0.01
            guard mode.pixelWidth == mode.width * 2, matchesShape, mode.height >= 640 else { continue }
            let size = DisplaySize(pointWidth: mode.width, pointHeight: mode.height, retina: true)
            if !retina.contains(size) { retina.append(size) }
        }
        guard !retina.isEmpty else { return nil }

        let offered = [DisplaySize(pointWidth: native.pixelWidth, pointHeight: native.pixelHeight, retina: false)] + retina
        let standard = retina.first { $0.pointWidth * 2 == native.pixelWidth } ?? retina[0]
        let current = CGDisplayCopyDisplayMode(id).map {
            DisplaySize(pointWidth: $0.width, pointHeight: $0.height, retina: $0.pixelWidth > $0.width)
        }
        self.init(
            name: screen.localizedName, pixelWidth: native.pixelWidth, pixelHeight: native.pixelHeight,
            refreshHertz: max(screen.maximumFramesPerSecond, 60), sizes: offered, defaultSize: standard,
            currentSize: current.flatMap { offered.contains($0) ? $0 : nil } ?? standard)
    }
}

/// A window onto one server. Its settings are in the title bar's menu: which of this Mac's displays to
/// optimize for, the scaling that display offers, quality and sound.
final class ViewerWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    let server: KnownServer
    /// Set for a window that shows one app on the server instead of its whole screen.
    let app: PinnedApp?
    let window: NSWindow
    /// For a one-app window: the size last asked of the app, in pixels of the picture.
    private var wantedAppPixels: (width: Int, height: Int)?
    var onClose: (() -> Void)?
    /// Set by the command line to print one line of numbers a second.

    private let videoView = VideoView(frame: NSRect(x: 0, y: 0, width: 1512, height: 945))
    private let session: ViewerSession
    private var connection: ViewerConnection? { session.connection }
    private var settings: ViewerSettings {
        get { session.settings }
        set { session.settings = newValue }
    }
    private var hostName: String { session.hostName }
    private var status: String {
        get { session.status }
        set { session.status = newValue }
    }
    private let settingsMenu = NSMenu()
    private var screenChangeWork: DispatchWorkItem?
    private var shownSubtitle: String {
        // With nothing to report, the second line is the stream's numbers, after the Mac's name in a
        // one-app window.
        guard app != nil, status.isEmpty else { return session.subtitle }
        return [hostName, session.subtitle].filter { !$0.isEmpty }.joined(separator: " • ")
    }
    private let infoOverlay = StreamInfoOverlay()
    /// One choice for every viewer window, kept between launches.
    private var showsStreamInfo: Bool {
        get { ViewerSettings.showsStreamInfo }
        set { ViewerSettings.showsStreamInfo = newValue }
    }

    init(server: KnownServer, app: PinnedApp? = nil, settings override: ViewerSettings? = nil) {
        self.server = server
        self.app = app
        session = ViewerSession(server: server, settings: override)
        session.unlocksScreen = app == nil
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
            // As wide as the window allows: a narrow window shows fewer readings rather than cutting them off.
            infoOverlay.widthAnchor.constraint(equalTo: videoView.widthAnchor, constant: -40),
        ])
        infoOverlay.isHidden = !showsStreamInfo

        videoView.onFileDrag = { [weak self] drag in self?.session.handle(drag) }
        videoView.onInput = { [weak self] event in self?.session.send(event) }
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

    private var request: StreamRequest {
        guard let display = chosenDisplay else {
            // No display to read: the server shows its own display as it is.
            return StreamRequest(
                mode: .display, pixelWidth: 0, pixelHeight: 0, framesPerSecond: 60, audio: settings.playsSound,
                quality: settings.quality)
        }
        return display.request(with: settings, app: app.map { ($0.bundleID, wantedAppPixels) })
    }

    // MARK: settings menu

    /// The settings menu is made afresh each time it opens, so it always shows the present choices.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === settingsMenu else { return }
        menu.removeAllItems()
        var extraItems: [SettingsMenuItem] = []
        if app == nil, let frontApp = session.frontApp {
            let pinned = PinnedApp(bundleID: frontApp.bundleID, name: frontApp.name)
            extraItems.append(SettingsMenuItem(
                title: "Pin \(frontApp.name) to Dock", isOn: PinnedApps.isPinned(pinned, on: server)
            ) { [weak self] in self?.togglePin() })
        }
        // The displays are listed, though chosen automatically, so it is clear what the picture is made for.
        let sections = session.settingsMenu(
            for: chosenDisplay, displays: ViewerDisplay.all(), extraItems: extraItems,
            askForPassword: { [weak self] in self?.askForPassword() },
            toggleStreamInfo: { [weak self] in self?.toggleStreamInfo() },
            applied: { [weak self] in
                guard let self else { return }
                self.window.makeFirstResponder(self.videoView)
            })
        for (index, section) in sections.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            if let title = section.title { menu.addItem(header(title)) }
            for item in section.items { menu.addItem(SettingsMenuEntry(item)) }
        }
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// Puts a shortcut to the server's front app in this Mac's Dock, or takes it out again.
    private func togglePin() {
        guard let frontApp = session.frontApp else { return }
        let pinned = PinnedApp(bundleID: frontApp.bundleID, name: frontApp.name)
        if PinnedApps.isPinned(pinned, on: server) {
            PinnedApps.unpin(pinned, on: server)
        } else if let problem = PinnedApps.pin(pinned, on: server, icon: frontApp.iconPNG) {
            status = problem
        }
        window.makeFirstResponder(videoView)
    }

    /// Asks once for the server's login password and keeps it in the keychain; from then on it is typed
    /// at the server's lock screen whenever that is showing.
    private func askForPassword() {
        let prompt = session.passwordPrompt
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = prompt.placeholder
        alert.accessoryView = field
        alert.addButton(withTitle: prompt.confirm)
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        // Keys go to the password field, not to the server.
        KeyboardGrab.shared.target = nil
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
            _ = self.session.rememberPassword(field.stringValue)
        }
    }

    @objc private func toggleStreamInfo() {
        showsStreamInfo.toggle()
        infoOverlay.isHidden = !showsStreamInfo
        window.makeFirstResponder(videoView)
    }

    private func connect() {
        session.request = { [weak self] in
            self?.request ?? StreamRequest(mode: .display, pixelWidth: 0, pixelHeight: 0, framesPerSecond: 60)
        }
        session.displayName = { [weak self] in self?.chosenDisplay?.name }
        let name = server.name
        session.log = { line in ViewerLog.write("\(name) | \(line)") }
        session.onChange = { [weak self] in self?.sessionChanged() }
        session.onStream = { [weak self] description in
            self?.videoView.videoSize = CGSize(width: description.pixelWidth, height: description.pixelHeight)
            self?.fitWindowToApp(description)
        }
        session.onDragOffer = { [weak self] files in self?.videoView.remoteDrag = files }
        let renderer = videoView.useMetalRenderer() ? videoView.metalRenderer : nil
        session.start(in: videoView, renderer: renderer, fallback: videoView.displayLayer.sampleBufferRenderer)
        videoView.onFetch = { [weak self] file, destination, finished in
            guard let self else {
                finished(false)
                return
            }
            self.session.fetch(file, to: destination, finished: finished)
        }
        videoView.onDragOutBegan = { [weak self] in self?.session.callOffServerDrag() }
    }

    private func sessionChanged() {
        window.title = app?.name ?? hostName
        window.subtitle = shownSubtitle
        lockToolbarItem?.isHidden = !session.isEncrypted
        let readings = session.readings
        if readings.pixelWidth > 0 { infoOverlay.show(readings) }
    }

    // MARK: window

    /// Moving the window to another display re-makes the picture for that display.
    func windowDidChangeScreen(_ notification: Notification) {
        screenChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.session.refreshRequest() }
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
        session.refreshRequest()
    }

    /// In full screen the title bar hides with the menu bar and comes back when the pointer goes to
    /// the top of the screen, so the picture has the whole screen and keeps its shape.
    func window(
        _ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []
    ) -> NSApplication.PresentationOptions {
        [.fullScreen, .autoHideMenuBar, .autoHideToolbar]
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Coming to a one-app window brings its app to the front on the server too, so the keyboard
        // and clicks reach it even with other apps open there.
        if app != nil { connection?.activateApp() }
        KeyboardGrab.shared.target = { [weak self] event in self?.session.send(event) }
    }

    func windowDidResignKey(_ notification: Notification) {
        KeyboardGrab.shared.target = nil
    }

    func windowWillClose(_ notification: Notification) {
        KeyboardGrab.shared.target = nil
        session.stop()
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

/// A settings menu choice as a Mac menu item.
private final class SettingsMenuEntry: NSMenuItem {
    private let choose: (() -> Void)?

    init(_ item: SettingsMenuItem) {
        choose = item.action
        super.init(
            title: item.detail.map { "\(item.title)  (\($0))" } ?? item.title,
            action: item.action == nil ? nil : #selector(chosen), keyEquivalent: "")
        target = self
        state = item.isOn ? .on : .off
        isEnabled = item.isEnabled && item.action != nil
    }

    required init(coder: NSCoder) {
        fatalError("not used")
    }

    @objc private func chosen() {
        choose?()
    }
}
