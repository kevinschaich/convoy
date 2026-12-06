import AppKit
import SwiftUI

/// The servers this Mac knows, as live tiles inside the menu bar item's menu. Click one to open it.
final class MenuWallView: NSView {
    private static let tileSize = NSSize(width: 272, height: 196)
    private static let gap: CGFloat = 12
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

    /// Darkens the whole menu a little, so the live pictures stand out. On macOS 26 a menu's window is a
    /// glass view, whose tint is public; before, the menu keeps the look macOS gives it.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if #available(macOS 26.0, *), let glass = window?.contentView as? NSGlassEffectView {
            glass.tintColor = NSColor(white: 0, alpha: MenuWallView.tint)
        }
    }

    /// How dark the menu's glass is tinted: 0 leaves it as macOS draws it.
    private static let tint: CGFloat = 0.3

    func stop() {
        tiles.forEach { $0.stop() }
    }
}

/// One server's shared tile, in the menu: click it to open the server; under it, what SSH can do.
final class WallTile: NSHostingView<WallTileContent> {
    var onOpen: ((KnownServer) -> Void)? {
        didSet { refresh() }
    }

    private let preview: TilePreview
    private let ssh: SSHTileState
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    init(entry: ServerDirectory.Entry) {
        preview = TilePreview(entry)
        ssh = SSHTileState(server: entry.server, isOnline: entry.isOnline)
        super.init(rootView: WallTileContent(preview: preview, ssh: ssh, isHovered: false, act: { _ in }))
        refresh()
    }

    @MainActor required init(rootView: WallTileContent) {
        fatalError("not used")
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    /// Menus track the mouse themselves, so hovering is followed with a tracking area that is always on.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refresh()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refresh()
    }

    private func refresh() {
        rootView = WallTileContent(preview: preview, ssh: ssh, isHovered: isHovered) { [weak self] action in
            // The menu closes first, then the server opens or the SSH action runs.
            self?.enclosingMenuItem?.menu?.cancelTracking()
            guard let self else { return }
            let server = self.preview.server
            let open = self.onOpen
            DispatchQueue.main.async {
                if let action { action() } else { open?(server) }
            }
        }
    }

    func start() {
        preview.start()
    }

    func stop() {
        preview.stop()
    }
}

/// The tile's content: the shared tile with the SSH row under it. `act` is given the SSH action, or
/// nil when the tile itself was clicked.
struct WallTileContent: View {
    @ObservedObject var preview: TilePreview
    @ObservedObject var ssh: SSHTileState
    var isHovered: Bool
    var act: ((() -> Void)?) -> Void

    var body: some View {
        ServerTile(preview: preview, isHighlighted: isHovered, note: ssh.note) {
            SSHTileButton(ssh: ssh, act: act)
        }
        .onTapGesture { act(nil) }
    }
}
