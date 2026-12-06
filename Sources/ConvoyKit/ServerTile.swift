import AVFoundation
import SwiftUI

/// A server's small, slow live picture for a tile, and what to say about it. Changes nothing on the
/// server. Use from the main queue.
final class TilePreview: ObservableObject {
    enum Status: Equatable {
        case offline, connecting, live
        case needsAttention(String)

        var label: String {
            switch self {
            case .offline: return "Offline"
            case .connecting: return "Connecting…"
            case .live: return "Live"
            case .needsAttention: return "Needs attention"
            }
        }
    }

    let server: KnownServer
    @Published private(set) var status: Status
    let displayLayer = AVSampleBufferDisplayLayer()
    private var connection: ViewerConnection?

    init(_ entry: ServerDirectory.Entry) {
        server = entry.server
        status = entry.isOnline ? .connecting : .offline
        displayLayer.videoGravity = .resizeAspectFill
        displayLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    func start() {
        guard connection == nil else { return }
        let connection = ViewerConnection.preview(of: server)
        connection.renderer = displayLayer.sampleBufferRenderer
        connection.onState = { [weak self] state in
            switch state {
            case .connecting: self?.status = .connecting
            case .connected: self?.status = .live
            case .disconnected: self?.status = .offline
            }
        }
        connection.onNotice = { [weak self] message in self?.status = .needsAttention(message) }
        self.connection = connection
        connection.start()
    }

    func stop() {
        connection?.stop()
        connection = nil
    }
}

/// A server as a tile, the same on a Mac's menu and an iPhone's or iPad's list: its live picture, its
/// name and how it is. A platform may put a control over the picture's corner (`accessory`), and a
/// `note` said in place of how it is, such as what SSH is doing.
struct ServerTile<Accessory: View>: View {
    @ObservedObject var preview: TilePreview
    var isHighlighted = false
    var note = ""
    @ViewBuilder var accessory: Accessory

    #if os(macOS)
    private let cornerRadius: CGFloat = 6
    #else
    private let cornerRadius: CGFloat = 14
    #endif

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                shape.fill(Color(white: 0.08))
                if preview.status == .offline {
                    Image(systemName: "display")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.tertiary)
                } else {
                    PreviewPicture(layer: preview.displayLayer)
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            .overlay(alignment: .bottomTrailing) { accessory.padding(8) }
            .clipShape(shape)
            .overlay(shape.strokeBorder(isHighlighted ? Color.accentColor : .primary.opacity(0.15), lineWidth: isHighlighted ? 2 : 1))
            HStack(spacing: 6) {
                Circle()
                    .fill(preview.status == .live ? Color.green : preview.status == .offline ? .gray : .orange)
                    .frame(width: 7, height: 7)
                Text(preview.server.name)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(note.isEmpty ? preview.status.label : note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .help(statusHelp)
            }
        }
        .opacity(preview.status == .offline ? 0.7 : 1)
        .contentShape(Rectangle())
    }

    private var statusHelp: String {
        if case .needsAttention(let message) = preview.status { return message }
        return ""
    }
}

extension ServerTile where Accessory == EmptyView {
    init(preview: TilePreview, isHighlighted: Bool = false) {
        self.init(preview: preview, isHighlighted: isHighlighted) { EmptyView() }
    }
}

/// Shows a preview's video layer.
struct PreviewPicture {
    let layer: AVSampleBufferDisplayLayer
}

final class PreviewLayerView: PlatformView {
    let videoLayer: AVSampleBufferDisplayLayer

    init(_ videoLayer: AVSampleBufferDisplayLayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        layer?.addSublayer(videoLayer)
        #else
        layer.addSublayer(videoLayer)
        #endif
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        placeLayer()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        placeLayer()
    }
    #endif

    private func placeLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
    }
}

#if os(macOS)
extension PreviewPicture: NSViewRepresentable {
    func makeNSView(context: Context) -> PreviewLayerView { PreviewLayerView(layer) }
    func updateNSView(_ view: PreviewLayerView, context: Context) {}
}
#else
extension PreviewPicture: UIViewRepresentable {
    func makeUIView(context: Context) -> PreviewLayerView { PreviewLayerView(layer) }
    func updateUIView(_ view: PreviewLayerView, context: Context) {}
}
#endif
