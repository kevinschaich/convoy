import AppKit

/// The servers this Mac knows, as live tiles inside the menu bar item's menu. Click one to open it.
final class MenuWallView: NSView {
    private static let tileSize = NSSize(width: 272, height: 218)
    private static let gap: CGFloat = 10
    private var tiles: [WallTile] = []

    init(entries: [ServerDirectory.Entry], onOpen: @escaping (KnownServer) -> Void) {
        let columns = min(2, max(1, entries.count))
        let rows = Int(ceil(Double(entries.count) / Double(columns)))
        let size = NSSize(
            width: CGFloat(columns) * MenuWallView.tileSize.width + CGFloat(columns + 1) * MenuWallView.gap,
            height: CGFloat(rows) * MenuWallView.tileSize.height + CGFloat(rows + 1) * MenuWallView.gap)
        super.init(frame: NSRect(origin: .zero, size: size))

        for (index, entry) in entries.enumerated() {
            let tile = WallTile(entry: entry)
            tile.onOpen = onOpen
            tile.frame = NSRect(
                x: MenuWallView.gap + CGFloat(index % columns) * (MenuWallView.tileSize.width + MenuWallView.gap),
                y: size.height - MenuWallView.gap - MenuWallView.tileSize.height
                    - CGFloat(index / columns) * (MenuWallView.tileSize.height + MenuWallView.gap),
                width: MenuWallView.tileSize.width, height: MenuWallView.tileSize.height)
            addSubview(tile)
            tiles.append(tile)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    func start() {
        tiles.forEach { $0.start() }
    }

    func stop() {
        tiles.forEach { $0.stop() }
    }
}

/// One server: a small live picture with its name underneath.
final class WallTile: NSView {
    var onOpen: ((KnownServer) -> Void)?

    private let server: KnownServer
    private let videoView = VideoView(frame: .zero)
    private let nameLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private var connection: ViewerConnection?
    private var trackingArea: NSTrackingArea?
    private let isOnline: Bool
    /// What SSH can do for this server: one button, or a note when there is nothing to press.
    private let sshButton = NSButton(title: "", target: nil, action: nil)
    private let sshNote = NSTextField(labelWithString: "")
    private var sshAction: (() -> Void)?
    private var sshObserver: NSObjectProtocol?

    init(entry: ServerDirectory.Entry) {
        server = entry.server
        isOnline = entry.isOnline
        super.init(frame: .zero)
        wantsLayer = true

        videoView.wantsLayer = true
        videoView.layer?.cornerRadius = 6
        videoView.layer?.masksToBounds = true
        videoView.layer?.borderWidth = 1
        videoView.layer?.borderColor = NSColor.separatorColor.cgColor
        addSubview(videoView)

        nameLabel.stringValue = entry.server.name
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel)

        statusLabel.stringValue = entry.isOnline ? "Connecting…" : "Offline"
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .right
        addSubview(statusLabel)

        sshButton.bezelStyle = .push
        sshButton.controlSize = .small
        sshButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sshButton.target = self
        sshButton.action = #selector(pressSSH)
        addSubview(sshButton)
        sshNote.font = .systemFont(ofSize: 11)
        sshNote.textColor = .tertiaryLabelColor
        sshNote.lineBreakMode = .byTruncatingTail
        addSubview(sshNote)
        showSSH()
        sshObserver = NotificationCenter.default.addObserver(forName: SSHAccess.changed, object: nil, queue: .main) {
            [weak self] _ in self?.showSSH()
        }
    }

    deinit {
        if let sshObserver { NotificationCenter.default.removeObserver(sshObserver) }
    }

    /// A server Convoy cannot reach that refuses this Mac's key is most likely waiting for its disk
    /// to be unlocked after a restart; one Convoy can reach just needs the key put on it.
    private func showSSH() {
        let access = SSHAccess.shared
        let server = self.server
        var title: String?
        var note = ""
        switch access.state(of: server) {
        case nil: break
        case .checking?: note = "Checking SSH…"
        case .ready?:
            title = "New SSH Session"
            sshAction = { access.openSession(server) }
        case .atLoginWindow?:
            title = "Log In"
            note = "At its login window"
            sshAction = { access.logIn(server) }
        case .needsKey?:
            title = isOnline ? "Set Up SSH" : "Unlock Disk"
            sshAction = isOnline ? { access.setUp(server) } : { access.unlockDisk(server) }
        case .remoteLoginOff?: note = "Remote Login is off"
        case .unreachable?: note = isOnline ? "Not reachable over SSH" : ""
        case .note(let text)?: note = text
        }
        sshButton.title = title ?? ""
        sshButton.sizeToFit()
        sshButton.isHidden = title == nil
        sshNote.stringValue = note
        sshNote.isHidden = note.isEmpty
        sshButton.toolTip = title != "Log In" ? nil
            : SavedPasswords.has(server.id) ? "Logs \(server.name) in with its saved password"
            : "Opens Screen Sharing to log in at \(server.name)'s login window"
        needsLayout = true
    }

    @objc private func pressSSH() {
        enclosingMenuItem?.menu?.cancelTracking()
        let action = sshAction
        DispatchQueue.main.async { action?() }
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    override func layout() {
        super.layout()
        let sshRow: CGFloat = 26
        let labelHeight: CGFloat = 22
        videoView.frame = NSRect(
            x: 0, y: sshRow + labelHeight, width: bounds.width, height: bounds.height - labelHeight - sshRow)
        nameLabel.frame = NSRect(x: 2, y: sshRow, width: bounds.width * 0.6, height: 18)
        statusLabel.frame = NSRect(x: bounds.width * 0.6, y: sshRow, width: bounds.width * 0.4 - 2, height: 17)
        sshButton.frame.origin = NSPoint(x: -2, y: 2)
        // Beside the button when there is one, otherwise where it would be.
        let noteStart = sshButton.isHidden ? 2 : sshButton.frame.maxX + 6
        sshNote.frame = NSRect(x: noteStart, y: 4, width: bounds.width - noteStart - 2, height: 16)
    }

    /// The whole tile is one click target, apart from its SSH button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        if !sshButton.isHidden, sshButton.frame.contains(local) { return sshButton }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        videoView.layer?.borderColor = NSColor.controlAccentColor.cgColor
        videoView.layer?.borderWidth = 2
    }

    override func mouseExited(with event: NSEvent) {
        videoView.layer?.borderColor = NSColor.separatorColor.cgColor
        videoView.layer?.borderWidth = 1
    }

    override func mouseUp(with event: NSEvent) {
        enclosingMenuItem?.menu?.cancelTracking()
        let server = self.server
        let open = onOpen
        DispatchQueue.main.async { open?(server) }
    }

    func start() {
        guard connection == nil else { return }
        let id = server.id
        let fixed = server.addresses.compactMap(ServerDirectory.endpoint)
        let request = StreamRequest(mode: .preview, pixelWidth: 640, pixelHeight: 400, framesPerSecond: 10)
        let connection = ViewerConnection(request: request) {
            let known = DispatchQueue.main.sync { ServerDirectory.shared.endpoints(for: id) }
            return known.isEmpty ? fixed : known
        }
        connection.trustedCertificate = { DispatchQueue.main.sync { ServerDirectory.shared.trustedCertificate(for: id) } }
        connection.onCertificate = { certificate in ServerDirectory.shared.trust(certificate, for: id) }
        connection.renderer = videoView.displayLayer.sampleBufferRenderer
        connection.onState = { [weak self] state in
            switch state {
            case .connecting: self?.statusLabel.stringValue = "Connecting…"
            case .connected: self?.statusLabel.stringValue = "Live"
            case .disconnected: self?.statusLabel.stringValue = "Offline"
            }
        }
        connection.onNotice = { [weak self] message in
            self?.statusLabel.stringValue = "Needs attention"
            self?.toolTip = message
        }
        self.connection = connection
        connection.start()
    }

    func stop() {
        connection?.stop()
        connection = nil
    }
}
