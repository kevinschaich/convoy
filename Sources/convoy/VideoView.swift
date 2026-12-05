import AVFoundation
import AppKit

/// Shows a stream and, when `onInput` is set, turns the mouse over it into input for the server.
final class VideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    /// Set for a viewer window: the picture is drawn by this instead of the system's video layer, so
    /// ordinary white matches this screen's white and highlights go above it.
    private(set) var metalRenderer: MetalVideoRenderer?
    var onInput: ((InputEvent) -> Void)?
    var onClick: (() -> Void)?
    /// The stream's size in pixels, for mapping the mouse onto the picture.
    var videoSize = CGSize.zero {
        didSet { needsLayout = true }
    }

    private static let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 16, height: 16)), hotSpot: .zero)
    private var trackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        // Let highlights brighter than white through to a display that can show them.
        displayLayer.wantsExtendedDynamicRangeContent = true
        if #available(macOS 26.0, *) { displayLayer.preferredDynamicRange = .high }
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    /// Switches this view to drawing frames itself. Returns false if this Mac has no Metal device.
    func useMetalRenderer() -> Bool {
        guard metalRenderer == nil, let renderer = MetalVideoRenderer() else { return metalRenderer != nil }
        displayLayer.removeFromSuperlayer()
        layer?.addSublayer(renderer.layer)
        metalRenderer = renderer
        needsLayout = true
        return true
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { onInput != nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        if let metalLayer = metalRenderer?.layer {
            // The picture's own shape, centred; drawn at the screen's pixel density.
            let scale = window?.backingScaleFactor ?? 2
            let rect = pictureRect
            metalLayer.frame = rect
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = CGSize(width: rect.width * scale, height: rect.height * scale)
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    /// The server draws its own pointer into the picture, so hide this Mac's over it.
    override func cursorUpdate(with event: NSEvent) {
        if onInput != nil { VideoView.invisibleCursor.set() } else { super.cursorUpdate(with: event) }
    }

    override func resetCursorRects() {
        if onInput != nil { addCursorRect(bounds, cursor: VideoView.invisibleCursor) }
    }

    private var pictureRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    private func send(_ kind: InputEvent.Kind, _ event: NSEvent, button: Int = 0) {
        guard let onInput else { return }
        let point = convert(event.locationInWindow, from: nil)
        let picture = pictureRect
        var input = InputEvent(kind: kind)
        input.x = Double((point.x - picture.minX) / max(picture.width, 1))
        input.y = Double((point.y - picture.minY) / max(picture.height, 1))
        input.button = button
        input.clickCount = max(event.clickCount, 1)
        input.flags = UInt64(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
        onInput(input)
    }

    override func mouseDown(with event: NSEvent) {
        if let onClick, onInput == nil {
            onClick()
            return
        }
        window?.makeFirstResponder(self)
        send(.mouseDown, event, button: 0)
    }

    override func mouseUp(with event: NSEvent) { send(.mouseUp, event, button: 0) }
    override func mouseDragged(with event: NSEvent) { send(.mouseMove, event, button: 0) }
    override func rightMouseDown(with event: NSEvent) { send(.mouseDown, event, button: 1) }
    override func rightMouseUp(with event: NSEvent) { send(.mouseUp, event, button: 1) }
    override func rightMouseDragged(with event: NSEvent) { send(.mouseMove, event, button: 1) }
    override func otherMouseDown(with event: NSEvent) { send(.mouseDown, event, button: 2) }
    override func otherMouseUp(with event: NSEvent) { send(.mouseUp, event, button: 2) }
    override func otherMouseDragged(with event: NSEvent) { send(.mouseMove, event, button: 2) }
    override func mouseMoved(with event: NSEvent) { send(.mouseMove, event) }

    override func scrollWheel(with event: NSEvent) {
        guard let onInput else { return }
        let lineHeight = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
        var input = InputEvent(kind: .scroll)
        input.deltaX = Double(event.scrollingDeltaX) * lineHeight
        input.deltaY = Double(event.scrollingDeltaY) * lineHeight
        onInput(input)
    }
}
