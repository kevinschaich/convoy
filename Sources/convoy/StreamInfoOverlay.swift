import AppKit

/// A small panel over the bottom-left corner of the picture with the stream's resolution, frame
/// rate, bitrate, colour depth, whether it is high dynamic range, and frames dropped. Clicks pass through it to the picture.
final class StreamInfoOverlay: NSView {
    private let resolution = StreamInfoOverlay.valueLabel()
    private let frameRate = StreamInfoOverlay.valueLabel()
    private let bitrate = StreamInfoOverlay.valueLabel()
    private let colorDepth = StreamInfoOverlay.valueLabel()
    private let dynamicRange = StreamInfoOverlay.valueLabel()
    private let dropped = StreamInfoOverlay.valueLabel()

    /// Each reading's views, in the order shown.
    private var groups: [[NSView]] = []
    /// Which readings go first when there is not room for all: colour depth, HDR, dropped frames,
    /// bitrate, then frame rate. Resolution always stays.
    private static let dropOrder = [3, 4, 5, 2, 1]

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.72).cgColor
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        // Above the picture's own layer, which is added to the same parent.
        layer?.zPosition = 10

        let readings = [
            ("Resolution", resolution), ("Frame Rate", frameRate), ("Bitrate", bitrate), ("Color", colorDepth),
            ("HDR", dynamicRange), ("Dropped", dropped),
        ]
        var columns: [NSView] = []
        for (index, reading) in readings.enumerated() {
            let divider = index > 0 ? StreamInfoOverlay.divider() : nil
            if let divider { columns.append(divider) }
            let column = NSStackView(views: [StreamInfoOverlay.nameLabel(reading.0), reading.1])
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 3
            columns.append(column)
            groups.append([divider, column].compactMap { $0 })
        }
        let row = NSStackView(views: columns)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 16
        row.edgeInsets = NSEdgeInsets(top: 11, left: 18, bottom: 11, right: 18)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        // Wide enough for any rate, so the panel does not change width as the number does.
        bitrate.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        frameRate.widthAnchor.constraint(greaterThanOrEqualToConstant: 62).isActive = true
        show(
            pixelWidth: 0, pixelHeight: 0, framesPerSecond: 0, megabitsPerSecond: 0, bitsPerColor: 0,
            highDynamicRange: false, droppedFrames: 0)
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    /// `framesPerSecond` is the rate pictures are arriving at now, which falls when the server's
    /// screen is still; `droppedFrames` counts those skipped or lost since the stream began.
    func show(
        pixelWidth: Int, pixelHeight: Int, framesPerSecond: Double, megabitsPerSecond: Double, bitsPerColor: Int,
        highDynamicRange: Bool, droppedFrames: Int
    ) {
        resolution.stringValue = pixelWidth > 0 ? "\(pixelWidth) × \(pixelHeight)" : "—"
        frameRate.stringValue = String(format: "%.0f fps", framesPerSecond)
        bitrate.stringValue = StreamInfoOverlay.bitrateText(megabitsPerSecond)
        colorDepth.stringValue = bitsPerColor > 0 ? "\(bitsPerColor)-bit" : "—"
        dynamicRange.stringValue = highDynamicRange ? "On" : "Off"
        dropped.stringValue = "\(droppedFrames)"
        dynamicRange.textColor = NSColor(white: 1, alpha: highDynamicRange ? 1 : 0.5)
    }

    /// Shows as many readings as fit in a width.
    func fit(in width: CGFloat) {
        groups.joined().forEach { $0.isHidden = false }
        for index in StreamInfoOverlay.dropOrder {
            layoutSubtreeIfNeeded()
            if fittingSize.width <= width { return }
            groups[index].forEach { $0.isHidden = true }
        }
    }

    static func bitrateText(_ megabitsPerSecond: Double) -> String {
        if megabitsPerSecond >= 1000 { return String(format: "%.2f Gbit/s", megabitsPerSecond / 1000) }
        if megabitsPerSecond >= 10 { return String(format: "%.0f Mbit/s", megabitsPerSecond) }
        return String(format: "%.1f Mbit/s", megabitsPerSecond)
    }

    /// The panel never takes the mouse: everything under it still reaches the server.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    private static func nameLabel(_ name: String) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.attributedStringValue = NSAttributedString(
            string: name.uppercased(),
            attributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold), .kern: 0.9,
                .foregroundColor: NSColor(white: 1, alpha: 0.5),
            ])
        return label
    }

    private static func valueLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        label.textColor = .white
        return label
    }

    private static func divider() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([line.widthAnchor.constraint(equalToConstant: 1), line.heightAnchor.constraint(equalToConstant: 30)])
        return line
    }
}
