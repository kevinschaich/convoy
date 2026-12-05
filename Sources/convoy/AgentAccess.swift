import AppKit
import CoreImage

/// The servers as an AI agent uses them through Convoy's MCP server: a picture of each one's screen,
/// and its mouse and keyboard. Each server gets one agent connection, opened on first use and closed
/// after two idle minutes. It works beside any viewer window instead of taking over from it.
final class AgentAccess {
    static let shared = AgentAccess()

    private let lock = NSLock()
    private var sessions: [String: AgentSession] = [:]

    func session(for server: KnownServer) -> AgentSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessions[server.id], !existing.isClosed { return existing }
        let session = AgentSession(server: server) { [weak self] id in
            self?.lock.lock()
            self?.sessions.removeValue(forKey: id)
            self?.lock.unlock()
        }
        sessions[server.id] = session
        return session
    }
}

/// One agent's view of one server. Positions are pixels in its latest screenshot, from the top-left.
final class AgentSession {
    let server: KnownServer
    private let connection: ViewerConnection
    private let lock = NSLock()
    private var image: CVImageBuffer?
    private var imageArrived = Date.distantPast
    private var pictureSize = (width: 0, height: 0)
    private var lastUse = Date()
    private var locked = false
    private(set) var isClosed = false
    private let onClose: (String) -> Void

    fileprivate init(server: KnownServer, onClose: @escaping (String) -> Void) {
        self.server = server
        self.onClose = onClose
        let id = server.id
        let fixed = server.addresses.compactMap(ServerDirectory.endpoint)
        let request = StreamRequest(mode: .agent, pixelWidth: 1600, pixelHeight: 1000, framesPerSecond: 5)
        connection = ViewerConnection(request: request) {
            let known = DispatchQueue.main.sync { ServerDirectory.shared.endpoints(for: id) }
            return known.isEmpty ? fixed : known
        }
        connection.trustedCertificate = { DispatchQueue.main.sync { ServerDirectory.shared.trustedCertificate(for: id) } }
        connection.onCertificate = { certificate in ServerDirectory.shared.trust(certificate, for: id) }
        connection.onStream = { [weak self] description in
            guard let self else { return }
            self.lock.lock()
            self.pictureSize = (description.pixelWidth, description.pixelHeight)
            self.lock.unlock()
        }
        connection.onImage = { [weak self] image in
            guard let self else { return }
            self.lock.lock()
            self.image = image
            self.imageArrived = Date()
            self.lock.unlock()
        }
        connection.onLockState = { [weak self] isLocked in
            guard let self else { return }
            self.lock.lock()
            self.locked = isLocked
            self.lock.unlock()
        }
        connection.start()
        closeWhenIdle()
    }

    private func closeWhenIdle() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let idle = Date().timeIntervalSince(self.lastUse) > 120
            if idle { self.isClosed = true }
            self.lock.unlock()
            if idle {
                self.connection.stop()
                self.onClose(self.server.id)
            } else {
                self.closeWhenIdle()
            }
        }
    }

    private func touch() {
        lock.lock()
        lastUse = Date()
        lock.unlock()
    }

    /// The screen as it is now, as a JPEG, with its size in pixels. Waits up to `timeout` seconds for
    /// the connection and for a picture taken after this call.
    func screenshot(timeout: TimeInterval = 10) -> (jpeg: Data, width: Int, height: Int)? {
        touch()
        let asked = Date()
        connection.requestPicture()
        while Date().timeIntervalSince(asked) < timeout {
            lock.lock()
            let fresh = imageArrived > asked ? image : nil
            lock.unlock()
            if let fresh, let jpeg = Self.jpeg(fresh) {
                return (jpeg, CVPixelBufferGetWidth(fresh), CVPixelBufferGetHeight(fresh))
            }
            // A screen that is not changing sends nothing new until asked again.
            if Int(Date().timeIntervalSince(asked) * 10) % 10 == 5 { connection.requestPicture() }
            usleep(100_000)
        }
        return nil
    }

    /// True while the server shows its lock screen, where typing would go into the password field.
    var isLocked: Bool {
        lock.lock()
        defer { lock.unlock() }
        return locked
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pictureSize.width > 0
    }

    func click(x: Double, y: Double, button: Int, count: Int) {
        move(x: x, y: y)
        usleep(60_000)
        for click in 1...max(1, min(count, 3)) {
            send(.mouseDown, x: x, y: y, button: button, clickCount: click)
            usleep(40_000)
            send(.mouseUp, x: x, y: y, button: button, clickCount: click)
            usleep(80_000)
        }
    }

    func move(x: Double, y: Double) {
        send(.mouseMove, x: x, y: y)
    }

    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double) {
        move(x: fromX, y: fromY)
        usleep(60_000)
        send(.mouseDown, x: fromX, y: fromY)
        usleep(100_000)
        for step in 1...20 {
            let fraction = Double(step) / 20
            send(.mouseMove, x: fromX + (toX - fromX) * fraction, y: fromY + (toY - fromY) * fraction)
            usleep(20_000)
        }
        usleep(100_000)
        send(.mouseUp, x: toX, y: toY)
    }

    /// Scrolls at a point: positive `down` and `right` move further into the content.
    func scroll(x: Double, y: Double, down: Double, right: Double) {
        move(x: x, y: y)
        usleep(60_000)
        var event = place(.scroll, x: x, y: y)
        event.deltaY = -down
        event.deltaX = -right
        connection.send(event)
    }

    func type(_ text: String) {
        touch()
        var event = InputEvent(kind: .text)
        event.text = text
        connection.send(event)
    }

    /// Presses a key combination such as "cmd+shift+4", "return" or "ctrl+a". Nil when fine, or what
    /// was not understood.
    func press(_ combination: String) -> String? {
        touch()
        let parts = combination.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last, !keyName.isEmpty else { return "No key given" }
        var modifiers: [(code: Int, flag: UInt64)] = []
        for name in parts.dropLast() {
            guard let modifier = Self.modifiers[name] else { return "Unknown modifier \(name)" }
            modifiers.append(modifier)
        }
        let layoutKeys = DispatchQueue.main.sync { KeyboardLayoutKeys.current() }
        let code: Int
        var shifted = false
        if let named = Self.namedKeys[keyName] {
            code = named
        } else if keyName.count == 1, let character = keyName.first, let key = layoutKeys[character] {
            code = Int(key.code)
            shifted = key.modifiers.contains(.maskShift)
        } else {
            return "Unknown key \(keyName)"
        }
        if shifted, !modifiers.contains(where: { $0.code == 56 }) { modifiers.append((56, 1 << 17)) }
        var flags: UInt64 = 0
        for modifier in modifiers {
            flags |= modifier.flag
            sendKey(.flagsChanged, code: modifier.code, flags: flags)
        }
        sendKey(.keyDown, code: code, flags: flags)
        usleep(30_000)
        sendKey(.keyUp, code: code, flags: flags)
        for modifier in modifiers.reversed() {
            flags &= ~modifier.flag
            sendKey(.flagsChanged, code: modifier.code, flags: flags)
        }
        return nil
    }

    func unlockScreen(password: String) {
        touch()
        connection.unlock(with: password)
    }

    // MARK: helpers

    private func place(_ kind: InputEvent.Kind, x: Double, y: Double) -> InputEvent {
        lock.lock()
        let size = pictureSize
        lock.unlock()
        var event = InputEvent(kind: kind)
        event.x = size.width > 0 ? x / Double(size.width) : 0
        event.y = size.height > 0 ? y / Double(size.height) : 0
        return event
    }

    private func send(_ kind: InputEvent.Kind, x: Double, y: Double, button: Int = 0, clickCount: Int = 1) {
        touch()
        var event = place(kind, x: x, y: y)
        event.button = button
        event.clickCount = clickCount
        connection.send(event)
    }

    private func sendKey(_ kind: InputEvent.Kind, code: Int, flags: UInt64) {
        var event = InputEvent(kind: kind)
        event.keyCode = code
        event.flags = flags
        connection.send(event)
        usleep(15_000)
    }

    private static let context = CIContext()

    private static func jpeg(_ image: CVImageBuffer) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return context.jpegRepresentation(
            of: CIImage(cvImageBuffer: image), colorSpace: space,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.85])
    }

    private static let modifiers: [String: (code: Int, flag: UInt64)] = [
        "cmd": (55, 1 << 20), "command": (55, 1 << 20), "shift": (56, 1 << 17), "option": (58, 1 << 19),
        "alt": (58, 1 << 19), "ctrl": (59, 1 << 18), "control": (59, 1 << 18),
    ]

    /// Keys with no character, by name. These are positions on the keyboard, the same in every layout.
    private static let namedKeys: [String: Int] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "left": 123, "right": 124,
        "down": 125, "up": 126, "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]
}
