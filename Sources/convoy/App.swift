import AppKit

/// The whole app: a menu bar item. Its menu shows the servers as live tiles and one checkbox, Server
/// Mode. Checked, this Mac is a server and has nothing else to set. Each viewer window carries its own
/// two settings.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    struct LaunchOptions {
        var forceServer = false
        var settings: ViewerSettings?
    }

    private let options: LaunchOptions
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var wall: MenuWallView?
    private var viewers: [String: ViewerWindowController] = [:]

    init(options: LaunchOptions) {
        self.options = options
    }

    private var isServer: Bool {
        get { options.forceServer || UserDefaults.standard.bool(forKey: "serverMode") }
        set { UserDefaults.standard.set(newValue, forKey: "serverMode") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        installMainMenu()
        menu.autoenablesItems = false
        statusItem.menu = menu

        Server.shared.onChange = { [weak self] in self?.updateIcon() }
        applyMode()

    }

    func applicationWillTerminate(_ notification: Notification) {
        Server.shared.stopNow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func applyMode() {
        if isServer {
            viewers.values.forEach { $0.window.close() }
            ServerDirectory.shared.stop()
            Server.shared.start()
        } else {
            Server.shared.stop()
            ServerDirectory.shared.start()
        }
        updateIcon()
    }

    private func updateIcon() {
        let symbol = isServer
            ? (Server.shared.viewerCount > 0 ? "dot.radiowaves.left.and.right" : "display.and.arrow.down")
            : "rectangle.on.rectangle"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Convoy")
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        wall?.stop()
        wall = nil
        menu.removeAllItems()

        if isServer {
            let server = Server.shared
            let text = server.problem
                ?? server.port.map { "\(Server.computerName) · port \($0) · \(server.viewerCount) connected" }
                ?? "Starting…"
            menu.addItem(disabled(text))
            if !CGPreflightScreenCaptureAccess() { menu.addItem(disabled("Needs Screen Recording permission")) }
            if !AXIsProcessTrusted() { menu.addItem(disabled("Needs Accessibility permission for control")) }
        } else {
            let entries = ServerDirectory.shared.entries
            if entries.isEmpty {
                menu.addItem(disabled("Looking for Macs in Server Mode…"))
            } else {
                let wall = MenuWallView(entries: entries) { [weak self] server in self?.openViewer(server) }
                let item = NSMenuItem()
                item.view = wall
                menu.addItem(item)
                self.wall = wall
            }
        }

        menu.addItem(.separator())
        let serverItem = NSMenuItem(title: "Server Mode", action: #selector(toggleServer), keyEquivalent: "")
        serverItem.target = self
        serverItem.state = isServer ? .on : .off
        menu.addItem(serverItem)
        let quit = NSMenuItem(title: "Quit Convoy", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    func menuWillOpen(_ menu: NSMenu) {
        wall?.start()
    }

    func menuDidClose(_ menu: NSMenu) {
        wall?.stop()
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func toggleServer() {
        isServer.toggle()
        applyMode()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func openViewer(_ server: KnownServer) {
        if let existing = viewers[server.id] {
            existing.show()
            return
        }
        let viewer = ViewerWindowController(server: server, settings: options.settings)
        viewer.onClose = { [weak self] in
            guard let self else { return }
            self.viewers.removeValue(forKey: server.id)
            if self.viewers.isEmpty { NSApp.setActivationPolicy(.accessory) }
        }
        viewers[server.id] = viewer
        // With a viewer window open this is an ordinary app, in the Dock and in ⌘Tab, so the window can be
        // found again after switching away. With none it goes back to being only a menu bar item.
        NSApp.setActivationPolicy(.regular)
        viewer.show()
    }

    /// The menus an ordinary app needs, shown only while a viewer window is open.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Convoy", action: #selector(NSApplication.hide(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Convoy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    /// Clicking the Dock icon brings the viewer windows back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        viewers.values.forEach { $0.window.makeKeyAndOrderFront(nil) }
        return false
    }
}
