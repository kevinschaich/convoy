import AVFoundation
import UIKit

/// Shows a server's screen and turns what is done to it into the server's mouse and keyboard.
///
/// A finger works on the picture directly: tap to click where it lands (tap again for a double click),
/// drag to drag, two fingers to scroll, a two-finger tap or a long press to right-click, and pinch to
/// zoom into the picture. A trackpad or mouse on an iPad is the Mac's own pointer, with its clicks and
/// scrolling, and a hardware keyboard types on the Mac with every key and modifier.
final class StreamView: UIView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    /// Nil on a device without Metal, where the system's video layer shows the picture instead.
    let renderer = MetalVideoRenderer()
    let fallbackLayer = AVSampleBufferDisplayLayer()
    var onInput: ((InputEvent) -> Void)?
    /// Files being dragged on the server by the finger now down, set when the server offers them.
    var remoteDrag: [RemoteFile]?
    /// Those files were carried to the edge of the picture: they leave the server's drag and can be
    /// taken into this device.
    var onDragOut: (([RemoteFile]) -> Void)?

    /// The stream's size in pixels.
    var videoSize = CGSize.zero {
        didSet { setNeedsLayout() }
    }
    /// How many of the Mac's points the picture is across, so two fingers scroll by as much as they move.
    var desktopPointWidth: CGFloat = 0

    /// How far the picture is zoomed in: 1 shows all of it.
    private(set) var zoom: CGFloat = 1
    /// Where the zoomed picture's top-left sits, from where it sits unzoomed.
    private var zoomOffset = CGPoint.zero
    private var lastTap: (time: TimeInterval, place: CGPoint, count: Int)?
    /// Modifier keys held on a hardware keyboard, as the server's flags.
    private var heldModifiers: UInt64 = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        if let renderer {
            layer.addSublayer(renderer.layer)
        } else {
            fallbackLayer.videoGravity = .resizeAspect
            layer.addSublayer(fallbackLayer)
        }
        addGestures()
        addInteraction(UIPointerInteraction(delegate: self))
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    override var canBecomeFirstResponder: Bool { true }

    override func layoutSubviews() {
        super.layoutSubviews()
        clampZoom()
        placePicture()
    }

    /// The picture's place in the view, unzoomed.
    private var restingRect: CGRect {
        fittedPictureRect(for: videoSize, in: bounds)
    }

    /// Where the picture is drawn now.
    private var shownRect: CGRect {
        let rest = restingRect
        return CGRect(
            x: rest.minX * zoom + zoomOffset.x, y: rest.minY * zoom + zoomOffset.y, width: rest.width * zoom,
            height: rest.height * zoom)
    }

    private func placePicture() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fallbackLayer.frame = bounds
        if let metalLayer = renderer?.layer {
            metalLayer.frame = shownRect
            metalLayer.contentsScale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
            // Drawn at the stream's own pixels; the screen's pixels match them when the picture fills it.
            if videoSize.width > 0 { metalLayer.drawableSize = videoSize }
        }
        CATransaction.commit()
    }

    /// Keeps a zoomed picture covering the view, and an unzoomed one where it rests.
    private func clampZoom() {
        guard zoom > 1 else {
            zoom = 1
            zoomOffset = .zero
            return
        }
        let shown = shownRect
        var offset = zoomOffset
        if shown.width <= bounds.width {
            offset.x += bounds.midX - shown.midX
        } else {
            offset.x += max(0, bounds.maxX - shown.maxX) - max(0, shown.minX - bounds.minX)
        }
        if shown.height <= bounds.height {
            offset.y += bounds.midY - shown.midY
        } else {
            offset.y += max(0, bounds.maxY - shown.maxY) - max(0, shown.minY - bounds.minY)
        }
        zoomOffset = offset
    }

    func resetZoom() {
        zoom = 1
        zoomOffset = .zero
        placePicture()
    }

    // MARK: sending

    /// A point in this view as a place on the picture, 0–1 from its top-left.
    func place(of point: CGPoint) -> (x: Double, y: Double) {
        picturePlace(of: point, in: shownRect)
    }

    private func send(_ kind: InputEvent.Kind, at point: CGPoint, button: Int = 0, clickCount: Int = 1) {
        onInput?(.pointer(kind, at: point, in: shownRect, button: button, clickCount: clickCount, flags: heldModifiers))
    }

    private func click(at point: CGPoint, button: Int, clickCount: Int = 1) {
        send(.mouseMove, at: point)
        send(.mouseDown, at: point, button: button, clickCount: clickCount)
        send(.mouseUp, at: point, button: button, clickCount: clickCount)
    }

    private func scroll(by translation: CGPoint) {
        let shown = shownRect
        let desktopPointsPerViewPoint = desktopPointWidth > 0 ? desktopPointWidth / max(shown.width, 1) : 1
        var input = InputEvent(kind: .scroll)
        input.deltaX = Double(translation.x * desktopPointsPerViewPoint)
        input.deltaY = Double(translation.y * desktopPointsPerViewPoint)
        onInput?(input)
    }

    // MARK: touch

    private let tap = UITapGestureRecognizer()
    private let twoFingerTap = UITapGestureRecognizer()
    private let longPress = UILongPressGestureRecognizer()
    private let drag = UIPanGestureRecognizer()
    private let twoFingerPan = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private let pointerScroll = UIPanGestureRecognizer()
    private let hover = UIHoverGestureRecognizer()
    private var lastPanTranslation = CGPoint.zero
    private var pinchCentre = CGPoint.zero
    private var isDragging = false

    private func addGestures() {
        let finger = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.addTarget(self, action: #selector(tapped))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.addTarget(self, action: #selector(twoFingerTapped))
        longPress.minimumPressDuration = 0.5
        longPress.addTarget(self, action: #selector(longPressed))
        drag.maximumNumberOfTouches = 1
        drag.addTarget(self, action: #selector(dragged))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.addTarget(self, action: #selector(twoFingerPanned))
        pinch.addTarget(self, action: #selector(pinched))
        for recognizer in [tap, twoFingerTap, longPress, drag, twoFingerPan, pinch] as [UIGestureRecognizer] {
            recognizer.allowedTouchTypes = finger
            recognizer.delegate = self
            addGestureRecognizer(recognizer)
        }
        // A trackpad's two-finger scroll and a mouse's wheel arrive with no touches at all.
        pointerScroll.allowedScrollTypesMask = .all
        pointerScroll.allowedTouchTypes = []
        pointerScroll.addTarget(self, action: #selector(pointerScrolled))
        addGestureRecognizer(pointerScroll)
        hover.addTarget(self, action: #selector(hovered))
        addGestureRecognizer(hover)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        let pair: Set<ObjectIdentifier> = [ObjectIdentifier(gestureRecognizer), ObjectIdentifier(other)]
        return pair == [ObjectIdentifier(pinch), ObjectIdentifier(twoFingerPan)]
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: self)
        let now = ProcessInfo.processInfo.systemUptime
        // Taps close together in time and place make a double or triple click, as on a Mac.
        var count = 1
        if let lastTap, now - lastTap.time < 0.4, hypot(point.x - lastTap.place.x, point.y - lastTap.place.y) < 24 {
            count = min(lastTap.count + 1, 3)
        }
        lastTap = (now, point, count)
        becomeFirstResponderIfNeeded()
        click(at: point, button: 0, clickCount: count)
    }

    @objc private func twoFingerTapped(_ recognizer: UITapGestureRecognizer) {
        click(at: recognizer.location(in: self), button: 1)
    }

    @objc private func longPressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, !isDragging else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        click(at: recognizer.location(in: self), button: 1)
    }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        let point = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            // The drag starts where the finger first touched, not where it had moved to when the
            // movement was recognised.
            let translation = recognizer.translation(in: self)
            let start = CGPoint(x: point.x - translation.x, y: point.y - translation.y)
            isDragging = true
            send(.mouseMove, at: start)
            send(.mouseDown, at: start)
            send(.mouseMove, at: point)
        case .changed:
            guard isDragging else { return }
            // Files dragged on the server and carried to the edge are taken out of the picture: the
            // drag there is called off and they are offered on this device instead.
            let edge = bounds.insetBy(dx: 16, dy: 16).intersection(shownRect.insetBy(dx: 8, dy: 8))
            if let files = remoteDrag, !edge.contains(point) {
                remoteDrag = nil
                isDragging = false
                onDragOut?(files)
                return
            }
            send(.mouseMove, at: point)
        default:
            if isDragging { send(.mouseUp, at: point) }
            isDragging = false
            remoteDrag = nil
        }
    }

    @objc private func twoFingerPanned(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        if recognizer.state == .began { lastPanTranslation = .zero }
        let step = CGPoint(x: translation.x - lastPanTranslation.x, y: translation.y - lastPanTranslation.y)
        lastPanTranslation = translation
        // While pinching, two fingers move the zoomed picture; otherwise they scroll the Mac.
        if pinch.state == .began || pinch.state == .changed {
            zoomOffset.x += step.x
            zoomOffset.y += step.y
            clampZoom()
            placePicture()
        } else if recognizer.state == .changed {
            scroll(by: step)
        }
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        let centre = recognizer.location(in: self)
        if recognizer.state == .began { pinchCentre = centre }
        guard recognizer.state == .changed else {
            if zoom < 1.05 { UIView.animate(withDuration: 0.2) { self.resetZoom() } }
            return
        }
        let newZoom = min(max(zoom * recognizer.scale, 1), 6)
        recognizer.scale = 1
        // The place under the fingers stays under them.
        let ratio = newZoom / zoom
        zoomOffset = CGPoint(x: centre.x - (centre.x - zoomOffset.x) * ratio, y: centre.y - (centre.y - zoomOffset.y) * ratio)
        zoom = newZoom
        clampZoom()
        placePicture()
    }

    // MARK: pointer

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        send(.mouseMove, at: recognizer.location(in: self))
    }

    @objc private func pointerScrolled(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        if recognizer.state == .began { lastPanTranslation = .zero }
        guard recognizer.state == .changed else { return }
        scroll(by: CGPoint(x: translation.x - lastPanTranslation.x, y: translation.y - lastPanTranslation.y))
        lastPanTranslation = translation
    }

    /// The Mac draws its own pointer into the picture, so the iPad's is hidden over it.
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }

    /// A trackpad's or mouse's clicks come as touches of their own, which the gestures above ignore:
    /// they press and release the Mac's buttons exactly.
    private func pointerButton(_ event: UIEvent?) -> Int {
        guard let mask = event?.buttonMask else { return 0 }
        if mask.contains(.secondary) { return 1 }
        if mask.contains(.button(3)) { return 2 }
        return 0
    }

    private var pointerButtonsHeld: [ObjectIdentifier: Int] = [:]

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where touch.type == .indirectPointer {
            let button = pointerButton(event)
            pointerButtonsHeld[ObjectIdentifier(touch)] = button
            becomeFirstResponderIfNeeded()
            send(.mouseDown, at: touch.location(in: self), button: button, clickCount: max(touch.tapCount, 1))
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where touch.type == .indirectPointer {
            send(.mouseMove, at: touch.location(in: self), button: pointerButtonsHeld[ObjectIdentifier(touch)] ?? 0)
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        releasePointer(touches)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        releasePointer(touches)
        super.touchesCancelled(touches, with: event)
    }

    private func releasePointer(_ touches: Set<UITouch>) {
        for touch in touches where touch.type == .indirectPointer {
            let button = pointerButtonsHeld.removeValue(forKey: ObjectIdentifier(touch)) ?? 0
            send(.mouseUp, at: touch.location(in: self), button: button, clickCount: max(touch.tapCount, 1))
        }
    }

    // MARK: keyboard

    /// False while the on-screen keyboard has the keys, which it passes on itself.
    var mayTakeKeyboard: () -> Bool = { true }

    /// Takes the hardware keyboard, unless the on-screen keyboard is up.
    private func becomeFirstResponderIfNeeded() {
        if mayTakeKeyboard(), !isFirstResponder { becomeFirstResponder() }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !handle(presses, down: false) { super.pressesCancelled(presses, with: event) }
    }

    /// Sends hardware keys to the server. False when none of the presses was a key.
    func handle(_ presses: Set<UIPress>, down: Bool) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key, let code = MacKeys.code(for: key.keyCode) else { continue }
            handled = true
            if let flag = MacKeys.modifierFlag(for: key.keyCode) {
                if flag == MacKeys.capsLock {
                    // Caps Lock is reported as held while it is on.
                    heldModifiers = MacKeys.flags(key.modifierFlags) & MacKeys.capsLock | heldModifiers & ~MacKeys.capsLock
                } else if down {
                    heldModifiers |= flag
                } else {
                    heldModifiers &= ~flag
                }
                var input = InputEvent(kind: .flagsChanged)
                input.keyCode = code
                input.flags = heldModifiers
                onInput?(input)
                continue
            }
            var input = InputEvent(kind: down ? .keyDown : .keyUp)
            input.keyCode = code
            input.flags = heldModifiers
            onInput?(input)
        }
        return handled
    }

    /// Lets go of modifiers the server thinks are held, when the keyboard went elsewhere mid-press.
    func releaseModifiers() {
        guard heldModifiers != 0 else { return }
        heldModifiers = 0
        var input = InputEvent(kind: .flagsChanged)
        input.keyCode = 0x37
        onInput?(input)
    }
}
