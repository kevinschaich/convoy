import AppKit

/// The servers this Mac knows, as live tiles inside the menu bar item's menu. Click one to open it.
final class MenuWallView: NSView {
    private static let tileSize = NSSize(width: 272, height: 192)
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

    init(entry: ServerDirectory.Entry) {
        server = entry.server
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
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    override func layout() {
        super.layout()
        let labelHeight: CGFloat = 22
        videoView.frame = NSRect(x: 0, y: labelHeight, width: bounds.width, height: bounds.height - labelHeight)
        nameLabel.frame = NSRect(x: 2, y: 0, width: bounds.width * 0.6, height: 18)
        statusLabel.frame = NSRect(x: bounds.width * 0.6, y: 0, width: bounds.width * 0.4 - 2, height: 17)
    }

    /// The whole tile is one click target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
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
