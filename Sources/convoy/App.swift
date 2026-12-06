import AppKit
import ServiceManagement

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
        get { PinnedApps.launch == nil && (options.forceServer || UserDefaults.standard.bool(forKey: "serverMode")) }
        set { UserDefaults.standard.set(newValue, forKey: "serverMode") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ServerDirectory.shared.ownServerID = Server.identity
        if let pinned = PinnedApps.launch {
            startAsShortcut(to: pinned.app, on: pinned.server)
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        installMainMenu()
        menu.autoenablesItems = false
        statusItem.menu = menu

        Server.shared.onChange = { [weak self] in self?.updateIcon() }
        applyMode()
        // A moment later, when the servers this Mac knows have been read.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            let servers = ServerDirectory.shared.entries.map(\.server)
            DispatchQueue.global(qos: .utility).async { PinnedApps.refreshShortcuts(knownServers: servers) }
        }
    }

    /// This copy of Convoy is a Dock shortcut to one app on a server: it shows that app in a window
    /// and nothing else, with no menu bar item, and quits when the window closes.
    private func startAsShortcut(to app: PinnedApp, on server: KnownServer) {
        // Quality, sound and the measured connection speed are the ones chosen in Convoy itself.
        UserDefaults.standard.addSuite(named: "com.kevinschaich.Convoy")
        KeyboardGrab.shared.asksForAccess = false
        installMainMenu()
        if let icon = PinnedApps.icon(for: app, on: server) { NSApp.applicationIconImage = icon }
        ServerDirectory.shared.start()
        openViewer(server, app: app)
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
            MCPServer.shared.stop()
            Server.shared.start()
            MessagesAgent.shared.start()
            // A server starts with its user's login, so after a restart it is back once someone logs in.
            try? SMAppService.mainApp.register()
        } else {
            Server.shared.stop()
            MessagesAgent.shared.stop()
            ServerDirectory.shared.start()
            MCPServer.shared.start()
            // Once the servers have answered: which of them this Mac can reach over SSH without a password.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                SSHAccess.shared.check(ServerDirectory.shared.entries.map(\.server))
            }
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
        if !isServer {
            let add = NSMenuItem(title: "Add Mac by Address…", action: #selector(addByAddress), keyEquivalent: "")
            add.target = self
            add.toolTip = "For a Mac that is not on this network and is not found by itself"
            menu.addItem(add)
            let agents = NSMenuItem(title: "Copy MCP Setup for AI Agents", action: #selector(copyAgentSetup), keyEquivalent: "")
            agents.target = self
            agents.toolTip = "Copies the command that adds Convoy to Claude Code; the address alone works in other agents"
            menu.addItem(agents)
        }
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
        if !isServer { SSHAccess.shared.check(ServerDirectory.shared.entries.map(\.server), unlessCheckedWithin: 30) }
    }

    func menuDidClose(_ menu: NSMenu) {
        wall?.stop()
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// Puts the command that gives an AI agent Convoy's tools on the clipboard.
    @objc private func copyAgentSetup() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("claude mcp add --transport http convoy \(MCPServer.shared.address)", forType: .string)
    }

    /// Asks for the address of a Mac in Server Mode that is not found by itself, and keeps it.
    @objc private func addByAddress() {
        let prompt = ServerDirectory.addressPrompt
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = prompt.placeholder
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ServerDirectory.shared.add(address: field.stringValue) { problem in
            guard let problem else { return }
            let failure = NSAlert()
            failure.messageText = "Couldn't add that Mac"
            failure.informativeText = problem
            failure.runModal()
        }
    }

    @objc private func toggleServer() {
        isServer.toggle()
        if !isServer { try? SMAppService.mainApp.unregister() }
        applyMode()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func openViewer(_ server: KnownServer, app: PinnedApp? = nil) {
        let key = server.id + (app.map { "|" + $0.bundleID } ?? "")
        if let existing = viewers[key] {
            existing.show()
            return
        }
        let viewer = ViewerWindowController(server: server, app: app, settings: options.settings)
        viewer.onClose = { [weak self] in
            guard let self else { return }
            self.viewers.removeValue(forKey: key)
            guard self.viewers.isEmpty else { return }
            if PinnedApps.launch != nil {
                NSApp.terminate(nil)
            } else {
                NSApp.setActivationPolicy(.accessory)
            }
        }
        viewers[key] = viewer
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
