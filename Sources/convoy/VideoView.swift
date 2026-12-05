import AVFoundation
import AppKit
import UniformTypeIdentifiers

/// Shows a stream and, when `onInput` is set, turns the mouse over it into input for the server.
final class VideoView: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    let displayLayer = AVSampleBufferDisplayLayer()
    /// Set for a viewer window: the picture is drawn by this instead of the system's video layer, so
    /// ordinary white matches this screen's white and highlights go above it.
    private(set) var metalRenderer: MetalVideoRenderer?
    var onInput: ((InputEvent) -> Void)?
    var onClick: (() -> Void)?
    /// What a drag of files over the picture is doing. Places are 0–1 from the picture's top-left.
    enum FileDrag {
        case entered(id: String, files: [URL], x: Double, y: Double)
        case moved(id: String, x: Double, y: Double)
        case left(id: String)
        case dropped(id: String, files: [URL], x: Double, y: Double)
    }

    /// Files being dragged on the server by the press now held: carried past the picture's edge,
    /// they become a drag on this Mac. Set when the server offers them.
    var remoteDrag: [RemoteFile]?
    /// Called when that drag has begun here, so the one on the server can be called off.
    var onDragOutBegan: (() -> Void)?
    /// Fetches an offered file to a place on this Mac and says whether it arrived.
    var onFetch: ((RemoteFile, URL, @escaping (Bool) -> Void) -> Void)?
    private static let fetchQueue = OperationQueue()

    var onFileDrag: ((FileDrag) -> Void)? {
        didSet { registerForDraggedTypes(onFileDrag == nil ? [] : [.fileURL]) }
    }
    /// The drag now over the picture, and where it was last reported.
    private var fileDragID: String?
    private var lastDragPlace = CGPoint(x: -1, y: -1)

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

    // Without the system-wide keyboard grab, keys come to this view like any other and are passed on.
    override func keyDown(with event: NSEvent) { forward(event, .keyDown) }
    override func keyUp(with event: NSEvent) { forward(event, .keyUp) }
    override func flagsChanged(with event: NSEvent) { forward(event, .flagsChanged) }

    private func forward(_ event: NSEvent, _ kind: InputEvent.Kind) {
        guard !KeyboardGrab.shared.isActive else { return }
        onInput?(KeyboardGrab.input(
            type: kind, keyCode: Int(event.keyCode),
            flags: UInt64(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)))
    }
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

    private func droppedFiles(_ sender: NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        // Folders are not sent: only files.
        return urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    private func place(of sender: NSDraggingInfo) -> CGPoint {
        let point = convert(sender.draggingLocation, from: nil)
        let picture = pictureRect
        return CGPoint(x: (point.x - picture.minX) / max(picture.width, 1), y: (point.y - picture.minY) / max(picture.height, 1))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let files = droppedFiles(sender)
        guard let onFileDrag, !files.isEmpty else { return [] }
        let id = UUID().uuidString
        fileDragID = id
        lastDragPlace = place(of: sender)
        onFileDrag(.entered(id: id, files: files, x: Double(lastDragPlace.x), y: Double(lastDragPlace.y)))
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let onFileDrag, let fileDragID else { return [] }
        let place = place(of: sender)
        if place != lastDragPlace {
            lastDragPlace = place
            onFileDrag(.moved(id: fileDragID, x: Double(place.x), y: Double(place.y)))
        }
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let fileDragID { onFileDrag?(.left(id: fileDragID)) }
        fileDragID = nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = droppedFiles(sender)
        guard let onFileDrag, let id = fileDragID, !files.isEmpty else { return false }
        fileDragID = nil
        let place = place(of: sender)
        onFileDrag(.dropped(id: id, files: files, x: Double(place.x), y: Double(place.y)))
        return true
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

    override func mouseUp(with event: NSEvent) {
        remoteDrag = nil
        send(.mouseUp, event, button: 0)
    }

    override func mouseDragged(with event: NSEvent) {
        if let files = remoteDrag, !bounds.contains(convert(event.locationInWindow, from: nil)) {
            remoteDrag = nil
            dragOut(files, with: event)
            return
        }
        send(.mouseMove, event, button: 0)
    }

    /// Files dragged on the server have been carried out of the picture: from here they are dragged
    /// on this Mac, as promises that are fetched from the server wherever they are dropped.
    private func dragOut(_ files: [RemoteFile], with event: NSEvent) {
        let place = convert(event.locationInWindow, from: nil)
        let items = files.map { file -> NSDraggingItem in
            let type = UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
            let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            promise.userInfo = file
            let item = NSDraggingItem(pasteboardWriter: promise)
            item.setDraggingFrame(
                NSRect(x: place.x - 32, y: place.y - 32, width: 64, height: 64), contents: NSWorkspace.shared.icon(for: type))
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
        onDragOutBegan?()
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider.userInfo as? RemoteFile)?.name ?? "File"
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        guard let file = filePromiseProvider.userInfo as? RemoteFile, let onFetch else {
            completionHandler(CocoaError(.fileReadUnknown))
            return
        }
        onFetch(file, url) { arrived in completionHandler(arrived ? nil : CocoaError(.fileReadUnknown)) }
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        VideoView.fetchQueue
    }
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
