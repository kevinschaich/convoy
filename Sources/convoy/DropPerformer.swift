import AppKit

/// Carries files over this Mac's desktop the way a person dragging them would: a real drag, begun
/// from a small unseen panel under the pointer and moved with the mouse. While the viewer holds
/// files over the picture the drag is held over the same place here, so the app underneath shows
/// where they would land; letting go there drops them, and leaving cancels.
final class DropPerformer: NSObject, NSDraggingSource {
    /// The drag under way, if any; one at a time. Use from the main queue.
    private static var current: DropPerformer?

    private let files: [URL]
    private var point: CGPoint
    private let completion: (_ accepted: Bool) -> Void
    private var panel: NSPanel?
    private var dragging = false
    private var pressed = false
    private var finished = false
    /// What was asked for before the drag had begun, carried out once it has.
    private var releasePoint: CGPoint?
    private var cancelled = false
    private let source = CGEventSource(stateID: .hidSystemState)

    /// Starts holding files over a point, in points from the top-left of the main display.
    /// `completion` runs when the drag ends and says whether the app underneath took the files.
    static func begin(_ files: [URL], at point: CGPoint, completion: @escaping (Bool) -> Void) {
        guard current == nil, !files.isEmpty else {
            completion(false)
            return
        }
        let performer = DropPerformer(files: files, point: point, completion: completion)
        current = performer
        performer.start()
    }

    static func move(to point: CGPoint) {
        current?.move(to: point)
    }

    /// Lets go of the files at a point.
    static func release(at point: CGPoint) {
        current?.release(at: point)
    }

    /// Takes the files away without dropping them.
    static func cancel() {
        current?.cancel()
    }

    private init(files: [URL], point: CGPoint, completion: @escaping (Bool) -> Void) {
        self.files = files
        self.point = point
        self.completion = completion
    }

    private func start() {
        let side: CGFloat = 48
        // AppKit measures from the bottom-left of the main display.
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let frame = NSRect(x: point.x - side / 2, y: mainHeight - point.y - side / 2, width: side, height: side)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // A panel hides itself while its app is not the active one, which this app never is.
        panel.hidesOnDeactivate = false
        // Said outright: left to itself, a window this faint lets clicks fall through it.
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        let view = DropSourceView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        view.onMouseDown = { [weak self] event in self?.beginDrag(from: view, with: event) }
        panel.contentView = view
        panel.orderFrontRegardless()
        self.panel = panel

        let pressPoint = point
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.pressed = true
            self.post(.leftMouseDown, at: pressPoint)
        }
        // If the press never reaches the panel there is no drag to wait for.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if !self.dragging { self.finish(accepted: false) }
        }
    }


    private func beginDrag(from view: NSView, with event: NSEvent) {
        let items = files.map { file -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: file as NSURL)
            item.setDraggingFrame(view.bounds, contents: NSWorkspace.shared.icon(forFile: file.path))
            return item
        }
        view.beginDraggingSession(with: items, event: event, source: self)
        // From here the panel lets the mouse through, so what the drag is over is the app beneath it.
        panel?.ignoresMouseEvents = true
        dragging = true
        // An app only notices a drag that moves.
        for step in 1...2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 * Double(step)) {
                self.post(.leftMouseDragged, at: CGPoint(x: self.point.x + CGFloat(step % 2), y: self.point.y + CGFloat(step % 2)))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if self.cancelled {
                self.cancel()
            } else if let releasePoint = self.releasePoint {
                self.release(at: releasePoint)
            }
        }
    }

    private func move(to point: CGPoint) {
        self.point = point
        if dragging { post(.leftMouseDragged, at: point) }
    }

    private func release(at point: CGPoint) {
        guard dragging else {
            releasePoint = point
            return
        }
        self.point = point
        post(.leftMouseDragged, at: point)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.post(.leftMouseUp, at: point) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.finish(accepted: false) }
    }

    private func cancel() {
        guard dragging else {
            cancelled = true
            return
        }
        // Escape is how a person calls off a drag; the button is then let go so none is left held.
        for keyDown in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: keyDown)?.post(tap: .cghidEventTap)
        }
        let point = self.point
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.post(.leftMouseUp, at: point) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.finish(accepted: false) }
    }

    private func post(_ type: CGEventType, at point: CGPoint) {
        guard !finished else { return }
        CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Copy for apps that take a file in; move for a folder, so the file ends up in it and not
        // also in the drop folder. Never a link: a folder would make an alias.
        [.copy, .move, .generic]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        finish(accepted: operation != [] && !cancelled)
    }

    private func finish(accepted: Bool) {
        guard !finished else { return }
        // A press that began no drag is let go, so the mouse button is never left held down.
        if pressed, !dragging { post(.leftMouseUp, at: point) }
        finished = true
        panel?.orderOut(nil)
        panel = nil
        DropPerformer.current = nil
        completion(accepted)
    }
}

/// Faint enough not to be seen, solid enough for a click to land on it.
private final class DropSourceView: NSView {
    var onMouseDown: ((NSEvent) -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.5, alpha: 0.06).setFill()
        bounds.fill()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
    }
}
