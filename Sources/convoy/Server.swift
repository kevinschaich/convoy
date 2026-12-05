import AppKit
import ApplicationServices
import Foundation
import Network

/// Shares this Mac. It has no settings: each viewer says what it wants and the server does it.
final class Server {
    static let shared = Server()

    /// A stable identity for this install, so a viewer recognises the same server on any address.
    static let identity: String = {
        if let saved = UserDefaults.standard.string(forKey: "serverIdentity") { return saved }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: "serverIdentity")
        return created
    }()

    static var computerName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    let queue = DispatchQueue(label: "convoy.server")
    /// Called on the main queue when the port or the viewer count changes.
    var onChange: (() -> Void)?

    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: ServerSession] = [:]
    private weak var controller: ServerSession?
    private let awake = DisplayAwake()
    private(set) var port: UInt16?
    private(set) var viewerCount = 0
    private(set) var problem: String?
    private var running = false

    func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            VirtualScreen.flushLeftovers()
            self.listen(on: ServicePort.first)
        }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(prompt)
    }

    func stop() {
        queue.async {
            guard self.running else { return }
            self.running = false
            self.listener?.cancel()
            self.listener = nil
            self.port = nil
            self.sessions.values.forEach { $0.close("this Mac stopped sharing") }
            self.sessions.removeAll()
            VirtualScreen.remove()
            self.awake.release()
            self.report()
        }
    }

    /// Runs on quit, so no virtual display is ever left behind.
    func stopNow() {
        queue.sync {
            self.listener?.cancel()
            self.sessions.values.forEach { $0.close("this Mac stopped sharing") }
            self.sessions.removeAll()
            VirtualScreen.remove()
        }
    }

    private func listen(on candidate: UInt16) {
        guard running else { return }
        guard candidate < ServicePort.first + ServicePort.count, let port = NWEndpoint.Port(rawValue: candidate) else {
            problem = "no free port in \(ServicePort.first)–\(ServicePort.first + ServicePort.count - 1)"
            report()
            return
        }
        guard let listener = try? NWListener(using: LinkParameters.tcp, on: port) else {
            listen(on: candidate + 1)
            return
        }
        listener.service = NWListener.Service(name: Server.computerName, type: ServicePort.bonjourType)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.port = candidate
                self.problem = nil
                self.report()
            case .failed:
                listener.cancel()
                self.listener = nil
                self.listen(on: candidate + 1)
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        let session = ServerSession(link: Link(connection: connection, queue: queue), server: self)
        sessions[ObjectIdentifier(session)] = session
        session.start()
        awake.hold()
        report()
    }

    func sessionClosed(_ session: ServerSession) {
        sessions.removeValue(forKey: ObjectIdentifier(session))
        if controller === session {
            controller = nil
            VirtualScreen.remove()
        }
        if sessions.isEmpty { awake.release() }
        report()
    }

    /// One viewer at a time uses the full picture and the keyboard; a newer one takes over.
    func makeController(_ session: ServerSession) {
        if let previous = controller, previous !== session {
            previous.close("Another viewer took over", takenOver: true)
        }
        controller = session
    }

    func isController(_ session: ServerSession) -> Bool {
        controller === session
    }

    private func report() {
        viewerCount = sessions.count
        DispatchQueue.main.async { self.onChange?() }
    }
}

/// One connected viewer: applies what it asks for and feeds it video.
final class ServerSession {
    private let link: Link
    private unowned let server: Server
    private var request: StreamRequest?
    private var pipeline: StreamPipeline?
    private var injector: InputInjector?
    private var clipboard: ClipboardSync?
    private var viewerClipboardText: String?
    private var displayWatch: DispatchSourceTimer?
    private var generation = 0
    private var retryCount = 0
    private var closed = false

    init(link: Link, server: Server) {
        self.link = link
        self.server = server
    }

    func start() {
        link.onReady = { [weak self] in
            self?.link.send(.hello, encodeJSON(Hello(id: Server.identity, name: Server.computerName)))
        }
        link.onMessage = { [weak self] kind, data in
            self?.handle(kind, data)
        }
        link.onClosed = { [weak self] _ in
            self?.finish()
        }
        link.start()
    }

    /// Sends the reason, and closes once it has left; closing straight away can cut the notice off.
    func close(_ reason: String, takenOver: Bool = false) {
        let link = self.link
        link.send(.notice, encodeJSON(Notice(message: reason, takenOver: takenOver ? true : nil))) {
            link.close(reason)
        }
        server.queue.asyncAfter(deadline: .now() + 1) { link.close(reason) }
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        displayWatch?.cancel()
        generation += 1
        pipeline?.stop()
        pipeline = nil
        injector?.releaseAll()
        let clipboard = self.clipboard
        DispatchQueue.main.async { clipboard?.stop() }
        server.sessionClosed(self)
    }

    private func handle(_ kind: MessageKind, _ data: Data) {
        switch kind {
        case .configure:
            guard let request = decodeJSON(StreamRequest.self, data) else { return }
            retryCount = 0
            apply(request)
        case .input:
            guard server.isController(self), let event = decodeJSON(InputEvent.self, data) else { return }
            if isPaste(event), Displays.isScreenLocked, let text = viewerClipboardText {
                injector?.type(text)
                return
            }
            injector?.inject(event)
        case .clipboard:
            guard server.isController(self) else { return }
            log("clipboard received from the viewer: \(data.count) bytes")
            viewerClipboardText = String(data: data, encoding: .utf8)
            clipboard?.receive(data)
        case .ping:
            var reply = data
            reply.appendBigEndian(hostClockNanoseconds())
            link.send(.pong, reply)
        case .keyframeRequest:
            pipeline?.requestKeyframe()
        case .speedTest:
            let milliseconds = data.count >= 4 ? Int(data.readBigEndian(at: 0) as UInt32) : 1500
            runSpeedTest(seconds: Double(min(max(milliseconds, 200), 5000)) / 1000)
        default:
            break
        }
    }

    /// Fills the connection for a moment so the viewer can measure what it carries.
    private func runSpeedTest(seconds: Double) {
        let link = self.link
        let chunk = Data(count: 1_000_000)
        let deadline = DispatchTime.now() + seconds
        DispatchQueue.global(qos: .userInitiated).async {
            while DispatchTime.now() < deadline, !link.isClosed {
                if link.pendingByteCount < 24_000_000 {
                    link.send(.speedData, chunk)
                } else {
                    usleep(200)
                }
            }
            link.send(.speedTest)
        }
    }

    /// Notices a size chosen in this Mac's own Displays settings, takes it as the new choice and tells
    /// the viewer, so the two never disagree.
    private func watchDisplay() {
        displayWatch?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: server.queue)
        timer.schedule(deadline: .now() + 2, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed, var request = self.request, request.displaySizes != nil,
                let id = VirtualScreen.displayID, let mode = CGDisplayCopyDisplayMode(id),
                let pointWidth = request.pointWidth, let pointHeight = request.pointHeight
            else { return }
            let retina = request.retina != false
            guard mode.width != pointWidth || mode.height != pointHeight || (mode.pixelWidth > mode.width) != retina else { return }
            let change = DisplayChange(pointWidth: mode.width, pointHeight: mode.height, retina: mode.pixelWidth > mode.width)
            self.log("display switched to \(change.pointWidth)x\(change.pointHeight) from this Mac's settings")
            request.pointWidth = change.pointWidth
            request.pointHeight = change.pointHeight
            request.retina = change.retina
            self.link.send(.displayChanged, encodeJSON(change))
            self.apply(request)
        }
        timer.resume()
        displayWatch = timer
    }

    private func log(_ text: String) {
        FileHandle.standardError.write(Data("\(Date()) server: \(text)\n".utf8))
    }

    /// ⌘V going down.
    private func isPaste(_ event: InputEvent) -> Bool {
        let commandFlag: UInt64 = 1 << 20
        return event.kind == .keyDown && event.keyCode == 9 && event.flags & commandFlag != 0
    }

    private func notify(_ message: String) {
        link.send(.notice, encodeJSON(Notice(message: message)))
    }

    private func apply(_ request: StreamRequest) {
        guard !closed else { return }
        self.request = request
        generation += 1
        let appliedGeneration = generation
        pipeline?.stop()
        pipeline = nil

        guard CGPreflightScreenCaptureAccess() else {
            notify("\(Server.computerName) needs Screen Recording permission for Convoy (System Settings › Privacy & Security)")
            retry(appliedGeneration, afterSeconds: 3)
            return
        }

        let framesPerSecond = min(max(request.framesPerSecond, 1), 120)
        let observes = request.mode == .preview
        let plan = observes ? previewPlan(request) : controllerPlan(request)
        let settings = EncoderSettings(
            width: plan.width, height: plan.height, framesPerSecond: observes ? min(framesPerSecond, 10) : framesPerSecond,
            quality: observes ? 0.5 : 1.0,
            bitsPerSecond: observes
                ? nil : (request.quality ?? .lossless).targetMegabitsPerSecond.map { $0 * 1_000_000 },
            fullColorResolution: !observes && (request.quality ?? .lossless).keepsFullColor,
            wideColor: CGDisplayCopyColorSpace(plan.displayID).name == CGColorSpace.displayP3,
            // Convoy's own display is created as a high-dynamic-range one; a real monitor may not be.
            highDynamicRange: !observes && (request.quality ?? .lossless).keepsFullColor
                && plan.usesVirtualDisplay)
        let description = StreamDescription(
            mode: request.mode, pixelWidth: plan.width, pixelHeight: plan.height,
            framesPerSecond: settings.framesPerSecond,
            displayRefreshHertz: Displays.refreshHertz(plan.displayID), usesVirtualDisplay: plan.usesVirtualDisplay,
            highDynamicRange: settings.highDynamicRange, bitsPerColor: settings.fullColorResolution ? 10 : 8)
        link.send(.stream, encodeJSON(description))

        if !observes {
            injector = InputInjector(displayID: plan.displayID)
            startClipboard()
            if plan.usesVirtualDisplay, request.displaySizes != nil, displayWatch == nil { watchDisplay() }
        }

        let sendsAudio = request.audio == true && !observes
        let pipeline = StreamPipeline(
            displayID: plan.displayID, settings: settings, link: link, sendsAudio: sendsAudio
        ) { [weak self] reason in
            self?.server.queue.async {
                guard let self, self.generation == appliedGeneration else { return }
                self.retry(appliedGeneration, afterSeconds: 0.5)
            }
        }
        self.pipeline = pipeline
        pipeline.start { [weak self] error in
            guard let self, let error else { return }
            self.server.queue.async {
                guard self.generation == appliedGeneration else { return }
                self.notify("\(Server.computerName) could not start the stream: \(error)")
                self.retry(appliedGeneration, afterSeconds: 1)
            }
        }
    }

    /// Displays come and go (a virtual display replaced, a monitor unplugged); try the same request again.
    private func retry(_ appliedGeneration: Int, afterSeconds seconds: Double) {
        guard retryCount < 8 else { return }
        retryCount += 1
        server.queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == appliedGeneration, !self.closed, let request = self.request else { return }
            self.apply(request)
        }
    }

    private struct Plan {
        var displayID: CGDirectDisplayID
        var width: Int
        var height: Int
        var usesVirtualDisplay: Bool
    }

    /// The video wall's picture: whatever the main display shows, scaled down. Changes nothing on this Mac.
    private func previewPlan(_ request: StreamRequest) -> Plan {
        let displayID = CGMainDisplayID()
        let size = fit(Displays.pixelSize(displayID), into: (min(request.pixelWidth, 1280), min(request.pixelHeight, 800)))
        return Plan(displayID: displayID, width: size.width, height: size.height, usesVirtualDisplay: false)
    }

    private func controllerPlan(_ request: StreamRequest) -> Plan {
        server.makeController(self)
        return displayPlan(request) ?? ownDisplayPlan()
    }

    /// This Mac's main display as it is.
    private func ownDisplayPlan() -> Plan {
        let displayID = CGMainDisplayID()
        let native = Displays.pixelSize(displayID)
        return Plan(displayID: displayID, width: even(native.width), height: even(native.height), usesVirtualDisplay: false)
    }

    /// The viewer named one of its own displays: give this Mac a display that offers the same sizes,
    /// put it in the size the viewer chose, and stream it at that display's native pixels. A scaled
    /// size is drawn at twice its points and resampled to those pixels, as a real Mac does for a monitor.
    private func displayPlan(_ request: StreamRequest) -> Plan? {
        guard let sizes = request.displaySizes, !sizes.isEmpty, sizes.allSatisfy({ $0.count == 2 }),
            let pointWidth = request.pointWidth, let pointHeight = request.pointHeight
        else { return nil }
        let panel = (width: even(min(max(request.pixelWidth, 1280), 7680)), height: even(min(max(request.pixelHeight, 720), 4320)))
        let scale = request.retina == false ? 1 : 2
        guard Displays.hasNoMonitor else {
            let displayID = CGMainDisplayID()
            let native = Displays.pixelSize(displayID)
            let size = fit(native, into: (min(panel.width, native.width), min(panel.height, native.height)))
            return Plan(displayID: displayID, width: size.width, height: size.height, usesVirtualDisplay: false)
        }
        // The list holds the Retina sizes. macOS adds the one-to-one sizes, the native resolution
        // among them, by itself.
        let retinaSizes = sizes.filter { $0[0] * 2 <= 7680 && $0[1] * 2 <= 4320 }
        let shape = VirtualScreen.Shape(
            pointSizes: retinaSizes, refreshHertz: min(max(request.framesPerSecond, 30), 120), pointWidth: pointWidth,
            pointHeight: pointHeight, pixelWidth: pointWidth * scale, pixelHeight: pointHeight * scale)
        guard let displayID = VirtualScreen.ensure(shape) else {
            notify("\(Server.computerName) could not create a \(pointWidth)×\(pointHeight) display; showing its own display")
            return ownDisplayPlan()
        }
        return Plan(displayID: displayID, width: panel.width, height: panel.height, usesVirtualDisplay: true)
    }

    private func startClipboard() {
        guard clipboard == nil else { return }
        let sync = ClipboardSync { [weak self] data in
            self?.log("clipboard sent to the viewer: \(data.count) bytes")
            self?.link.send(.clipboard, data)
        }
        clipboard = sync
        DispatchQueue.main.async { sync.start(sendCurrent: false) }
    }

    private func even(_ value: Int) -> Int {
        value & ~1
    }

    private func fit(_ source: (width: Int, height: Int), into box: (Int, Int)) -> (width: Int, height: Int) {
        guard source.width > 0, source.height > 0 else { return (even(box.0), even(box.1)) }
        let scale = min(Double(box.0) / Double(source.width), Double(box.1) / Double(source.height), 1)
        return (even(max(Int(Double(source.width) * scale), 64)), even(max(Int(Double(source.height) * scale), 64)))
    }
}
