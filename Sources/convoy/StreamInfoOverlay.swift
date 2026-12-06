import AppKit
import SwiftUI

/// The stream info panel over a viewer window's picture. Clicks pass through it to the picture.
final class StreamInfoOverlay: NSHostingView<StreamInfoPanel> {
    init() {
        super.init(rootView: StreamInfoPanel(readings: StreamReadings()))
        translatesAutoresizingMaskIntoConstraints = false
        sizingOptions = [.intrinsicContentSize]
        wantsLayer = true
        // Above the picture's own layer, which is added to the same parent.
        layer?.zPosition = 10
    }

    @MainActor required init(rootView: StreamInfoPanel) {
        super.init(rootView: rootView)
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    func show(_ readings: StreamReadings) {
        rootView = StreamInfoPanel(readings: readings)
    }

    /// The panel never takes the mouse: everything under it still reaches the server.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
