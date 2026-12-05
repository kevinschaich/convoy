import AppKit
import ApplicationServices
import Foundation
import Network

/// Shares this Mac. It has no settings: each viewer says what it wants and the server does it.
final class Server {
    static let shared = Server()

    /// A stable identity for this install, so a viewer recognises the same server on any address.
    static var identity: String {
        if let saved = UserDefaults.standard.string(forKey: "serverIdentity") { return saved }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: "serverIdentity")
        return created
    }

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
    private var frontAppObserver: NSObjectProtocol?

    func start() {
        if frontAppObserver == nil {
            frontAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.announceFrontApp() }
        }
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
        guard let identity = Encryption.serverIdentity else {
            problem = "could not make the certificate it encrypts with"
            report()
            return
        }
        guard let listener = try? NWListener(using: LinkParameters.server(identity), on: port) else {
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
        if controller === session { controller = nil }
        // The display made for viewers goes once nobody is looking at it.
        if !sessions.values.contains(where: \.usesDisplay) { VirtualScreen.remove() }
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

    /// True while a drag is being held on this Mac for a viewer. Every viewer's mouse and keyboard
    /// wait meanwhile: the drag is carried by the same mouse they would be moving.
    var holdingDrag = false

    var hasController: Bool {
        controller != nil
    }

    /// Tells the controlling viewer which app is in front, so it can offer a shortcut to it.
    func announceFrontApp() {
        DispatchQueue.main.async {
            guard let running = NSWorkspace.shared.frontmostApplication, let bundleID = running.bundleIdentifier,
                bundleID != Bundle.main.bundleIdentifier
            else { return }
            let app = RemoteApp(
                bundleID: bundleID, name: running.localizedName ?? bundleID, iconPNG: running.icon.flatMap(Server.png))
            self.queue.async { self.controller?.send(app) }
        }
    }

    /// An icon as a 256-pixel PNG.
    private static func png(_ icon: NSImage) -> Data? {
        let size = 256
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        icon.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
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
    /// The screen's locked state as last told to the viewer, and whether the saved password has been
    /// tried since it locked: it is tried once, so a wrong one cannot lock the account out.
    private var lockWatch: DispatchSourceTimer?
    private var toldLocked: Bool?
    private var triedPassword = false
    private var displayWatch: DispatchSourceTimer?
    private var generation = 0
    private var retryCount = 0
    private var closed = false
    /// For a viewer of one app: the window being shown, the app that was opened for it, and what the
    /// viewer was last told about the picture.
    private var appWindow: AppWindow?
    private var openedApp: String?
    private var appWatch: DispatchSourceTimer?
    private var appWaitCount = 0
    private var lastDescription: StreamDescription?
    /// Files the viewer is holding over the picture: where each will be written here, the one being
    /// written now, and whether they have been let go.
    private var hover: (dropID: String, files: [URL])?
    private var incomingFile: (key: String, handle: FileHandle)?
    private var hoverReleased = false
    /// For noticing files being dragged here by the viewer's mouse: the drag pasteboard's count
    /// when the button went down, when it was last looked at, and the files last offered.
    private var dragBaseline: Int?
    private var lastDragCheck = DispatchTime.now()
    private var offeredFiles: [String: URL] = [:]

    /// True while this viewer is shown a display, as opposed to a menu tile's preview.
    var usesDisplay: Bool {
        !closed && request?.mode == .display
    }

    /// A viewer of one app: it works beside the controlling viewer and may use the mouse on that app.
    /// An AI agent: may use the mouse and keyboard beside the controlling viewer.
    private var isAgent: Bool {
        request?.mode == .agent
    }

    /// Whoever may use this Mac's mouse and keyboard through this session.
    private var mayControl: Bool {
        server.isController(self) || showsOneApp || isAgent
    }

    private var showsOneApp: Bool {
        request?.appBundleID != nil
    }

    func send(_ app: RemoteApp) {
        link.send(.frontApp, encodeJSON(app))
    }

    init(link: Link, server: Server) {
        self.link = link
        self.server = server
    }

    func start() {
        link.onReady = { [weak self] in
            self?.link.send(.hello, encodeJSON(Hello(id: Server.identity, name: Server.computerName, account: NSUserName())))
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
        appWatch?.cancel()
        lockWatch?.cancel()
        generation += 1
        pipeline?.stop()
        pipeline = nil
        injector?.releaseAll()
        if hover != nil {
            server.holdingDrag = false
            DispatchQueue.main.async { DropPerformer.cancel() }
        }
        let clipboard = self.clipboard
        DispatchQueue.main.async { clipboard?.stop() }
        server.sessionClosed(self)
    }

    private func handle(_ kind: MessageKind, _ data: Data) {
        switch kind {
        case .configure:
            guard let request = decodeJSON(StreamRequest.self, data) else { return }
            retryCount = 0
            appWaitCount = 0
            if resizesAppOnly(request) { return }
            apply(request)
        case .input:
            guard mayControl, !server.holdingDrag, let event = decodeJSON(InputEvent.self, data) else { return }
            if showsOneApp, event.kind == .mouseDown, let bundleID = request?.appBundleID,
                injector?.appUnder(event).flatMap(NSRunningApplication.init(processIdentifier:))?.bundleIdentifier != bundleID
            {
                return
            }
            if isPaste(event), Displays.isScreenLocked, let text = viewerClipboardText, let injector {
                DispatchQueue.main.async { injector.typeAsKeys(text, pressingReturn: false) }
                return
            }
            injector?.inject(event)
            watchForDraggedFiles(after: event)
        case .unlock:
            unlock(with: data)
        case .fileRequest:
            guard mayControl, let wanted = decodeJSON(FileRequest.self, data) else { return }
            sendFile(wanted)
        case .clipboard:
            guard mayControl else { return }
            log("clipboard received from the viewer: \(data.count) bytes")
            viewerClipboardText = String(data: data, encoding: .utf8)
            clipboard?.receive(data)
        case .fileHover:
            guard mayControl, let hover = decodeJSON(FileHover.self, data) else { return }
            receive(hover)
        case .fileChunk:
            guard mayControl, let (chunk, bytes) = FileChunk.decode(data) else { return }
            receive(chunk, bytes)
        case .activate:
            if let bundleID = request?.appBundleID { open(bundleID) }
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

    /// Tells the controlling viewer, or an agent, whenever the screen locks or unlocks, and how it is now.
    private func watchLock() {
        guard lockWatch == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: server.queue)
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed, self.server.isController(self) || self.isAgent else { return }
            let locked = Displays.isScreenLocked
            guard locked != self.toldLocked else { return }
            self.toldLocked = locked
            if !locked { self.triedPassword = false }
            self.link.send(.lockState, encodeJSON(LockState(locked: locked)))
        }
        timer.resume()
        lockWatch = timer
    }

    /// Types the viewer's saved password at the lock screen and presses Return.
    private func unlock(with data: Data) {
        guard server.isController(self) || isAgent, Displays.isScreenLocked, !triedPassword, let injector,
            let password = String(data: data, encoding: .utf8), !password.isEmpty
        else { return }
        triedPassword = true
        log("typing the viewer's saved password at the lock screen")
        Displays.wakeDisplays(reason: "Convoy is unlocking this Mac")
        // A moment for the lock screen to come up after the display wakes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { injector.typeAsKeys(password, pressingReturn: true) }
        server.queue.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self, !self.closed, self.triedPassword, Displays.isScreenLocked else { return }
            self.notify("The saved password did not unlock \(Server.computerName)")
        }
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
        // A menu tile only watches; an agent watches at a modest size too but may also control.
        let observes = request.mode == .preview || request.mode == .agent
        let plan: Plan
        if observes {
            plan = request.mode == .agent ? previewPlan(request, largest: (1920, 1200)) : previewPlan(request)
        } else if let bundleID = request.appBundleID {
            guard let appPlan = appPlan(request, bundleID: bundleID) else {
                waitForAppWindow(appliedGeneration)
                return
            }
            plan = appPlan
        } else {
            plan = controllerPlan(request)
        }
        let settings = EncoderSettings(
            width: plan.width, height: plan.height, framesPerSecond: observes ? min(framesPerSecond, 10) : framesPerSecond,
            quality: request.mode == .agent ? 0.8 : observes ? 0.5 : 1.0,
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
        lastDescription = description

        if request.mode != .preview {
            let injector = InputInjector(displayID: plan.displayID)
            injector.region = appWindow?.frame
            self.injector = injector
        }
        if isAgent { watchLock() }
        if showsOneApp {
            startClipboard()
            watchAppWindow()
        }
        if server.isController(self) {
            startClipboard()
            if plan.usesVirtualDisplay, request.displaySizes != nil, displayWatch == nil { watchDisplay() }
            server.announceFrontApp()
            watchLock()
        }

        let sendsAudio = request.audio == true && !observes
        let pipeline = StreamPipeline(
            displayID: plan.displayID, settings: settings, link: link, sendsAudio: sendsAudio,
            appBundleID: request.appBundleID, sourceRect: plan.sourceRect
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
        /// Set to stream only this part of the display, in points from its top-left.
        var sourceRect: CGRect?
    }

    /// The video wall's picture: whatever the main display shows, scaled down. Changes nothing on this Mac.
    private func previewPlan(_ request: StreamRequest, largest: (width: Int, height: Int) = (1280, 800)) -> Plan {
        let displayID = CGMainDisplayID()
        let size = fit(
            Displays.pixelSize(displayID), into: (min(request.pixelWidth, largest.width), min(request.pixelHeight, largest.height)))
        return Plan(displayID: displayID, width: size.width, height: size.height, usesVirtualDisplay: false)
    }

    private func controllerPlan(_ request: StreamRequest) -> Plan {
        server.makeController(self)
        return displayPlan(request) ?? ownDisplayPlan()
    }

    /// For a viewer of one app: the picture is that app's front window and nothing more. Opens the
    /// app the first time. Returns nil while the app has no window to show yet.
    private func appPlan(_ request: StreamRequest, bundleID: String) -> Plan? {
        // A window needs a display to be on. Beside a controlling viewer that viewer's display is
        // used as it is; alone, this viewer gets one made for it like any other.
        if !server.hasController, VirtualScreen.displayID == nil { _ = displayPlan(request) }
        if openedApp != bundleID {
            openedApp = bundleID
            open(bundleID)
        }
        guard let window = AppWindows.frontWindow(ofBundleID: bundleID) else { return nil }
        appWindow = window
        let displayID = CGMainDisplayID()
        let bounds = CGDisplayBounds(displayID)
        let scale = Double(Displays.pixelSize(displayID).width) / max(Double(bounds.width), 1)
        return Plan(
            displayID: displayID, width: max(even(Int(window.frame.width * scale)), 128),
            height: max(even(Int(window.frame.height * scale)), 128), usesVirtualDisplay: Displays.isOurs(displayID),
            sourceRect: window.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY))
    }

    /// An app that was just opened takes a moment to put up a window; look again shortly.
    private func waitForAppWindow(_ appliedGeneration: Int) {
        guard appWaitCount < 60 else {
            notify("\(request?.appBundleID ?? "The app") has no window open on \(Server.computerName)")
            return
        }
        appWaitCount += 1
        server.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.generation == appliedGeneration, !self.closed, let request = self.request else { return }
            self.apply(request)
        }
    }

    /// Keeps the picture on the app's window: follows it when it moves, and starts the picture again
    /// at the new size once a resize has settled, or on another window when this one closes.
    private func watchAppWindow() {
        appWatch?.cancel()
        var unsettled: CGRect?
        let timer = DispatchSource.makeTimerSource(queue: server.queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.15)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed, let request = self.request, let shown = self.appWindow else { return }
            guard let now = AppWindows.current(shown) else {
                self.appWindow = nil
                self.apply(request)
                return
            }
            if now.frame.size != shown.frame.size {
                // Wait until two looks in a row agree, so a drag does not restart the picture each step.
                if unsettled == now.frame { self.apply(request) }
                unsettled = now.frame
            } else if now.frame.origin != shown.frame.origin {
                self.appWindow = now
                self.injector?.region = now.frame
                let bounds = CGDisplayBounds(CGMainDisplayID())
                self.pipeline?.move(to: now.frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY))
            }
        }
        timer.resume()
        appWatch = timer
    }

    /// When all a one-app viewer changed is the size it wants, the app's window is resized and the
    /// picture follows by itself. True when that was all there was to do.
    private func resizesAppOnly(_ wanted: StreamRequest) -> Bool {
        guard var previous = request, showsOneApp, pipeline != nil, let window = appWindow,
            let pixelWidth = wanted.appPixelWidth, let pixelHeight = wanted.appPixelHeight
        else { return false }
        previous.appPixelWidth = pixelWidth
        previous.appPixelHeight = pixelHeight
        guard previous == wanted else { return false }
        request = wanted
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let scale = Double(Displays.pixelSize(CGMainDisplayID()).width) / max(Double(bounds.width), 1)
        AppWindows.resize(window, to: CGSize(width: Double(pixelWidth) / scale, height: Double(pixelHeight) / scale))
        // An app that keeps its size sends no new picture; tell the viewer the size again so its
        // window goes back to fitting the app.
        server.queue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, !self.closed, let description = self.lastDescription,
                AppWindows.current(window)?.frame.size == window.frame.size, self.appWindow == window
            else { return }
            self.link.send(.stream, encodeJSON(description))
            self.pipeline?.requestKeyframe()
        }
        return true
    }

    /// While the viewer holds a mouse button and moves, looks for a drag of files having begun here
    /// (the system keeps what is being dragged on a pasteboard of its own) and tells the viewer, which
    /// can then carry the files out of the picture.
    private func watchForDraggedFiles(after event: InputEvent) {
        switch event.kind {
        case .mouseDown:
            DispatchQueue.main.async { [weak self] in
                let count = NSPasteboard(name: .drag).changeCount
                self?.server.queue.async { self?.dragBaseline = count }
            }
        case .mouseUp:
            dragBaseline = nil
        case .mouseMove:
            guard injector?.isPressing == true, let baseline = dragBaseline,
                DispatchTime.now().uptimeNanoseconds - lastDragCheck.uptimeNanoseconds > 100_000_000
            else { return }
            lastDragCheck = .now()
            DispatchQueue.main.async { [weak self] in
                let pasteboard = NSPasteboard(name: .drag)
                guard pasteboard.changeCount != baseline else { return }
                let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                let files = urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                self?.server.queue.async { self?.offer(files, pasteboardCount: pasteboard.changeCount) }
            }
        default:
            break
        }
    }

    private func offer(_ files: [URL], pasteboardCount: Int) {
        // Looked at once for each drag, whether or not it carries files.
        guard dragBaseline != nil else { return }
        dragBaseline = nil
        guard !files.isEmpty else { return }
        offeredFiles = [:]
        let offer = files.map { file -> RemoteFile in
            let id = UUID().uuidString
            offeredFiles[id] = file
            return RemoteFile(id: id, name: file.lastPathComponent)
        }
        link.send(.dragOffer, encodeJSON(offer))
    }

    /// Sends a file the viewer asked for, a piece at a time, each when the last has left.
    private func sendFile(_ wanted: FileRequest) {
        guard let file = offeredFiles[wanted.fileID], let handle = try? FileHandle(forReadingFrom: file) else {
            let failure = FileChunk(dropID: wanted.transferID, name: "", fileIndex: 0, fileCount: 1, endsFile: true, failed: true, x: 0, y: 0)
            link.send(.fileData, failure.encoded(with: Data()))
            return
        }
        sendPiece(of: file, handle: handle, transferID: wanted.transferID)
    }

    private func sendPiece(of file: URL, handle: FileHandle, transferID: String) {
        guard !closed else {
            try? handle.close()
            return
        }
        let bytes = (try? handle.read(upToCount: 1_000_000)) ?? Data()
        let endsFile = bytes.count < 1_000_000
        if endsFile { try? handle.close() }
        let chunk = FileChunk(dropID: transferID, name: file.lastPathComponent, fileIndex: 0, fileCount: 1, endsFile: endsFile, x: 0, y: 0)
        link.send(.fileData, chunk.encoded(with: bytes)) { [weak self] in
            guard !endsFile else { return }
            self?.server.queue.async { self?.sendPiece(of: file, handle: handle, transferID: transferID) }
        }
    }

    /// Where dropped files are kept on this Mac: they have to stay somewhere, since the app they are
    /// dropped on may go on using them.
    private static let dropFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/Convoy")

    /// Files came over the picture, moved, or left. On coming over, an empty file is made here for
    /// each, so there is something to hold over the app; the contents follow if they are dropped.
    private func receive(_ change: FileHover) {
        guard let injector else { return }
        var place = InputEvent(kind: .mouseMove)
        place.x = change.x
        place.y = change.y
        let point = injector.desktopPoint(place)
        switch change.phase {
        case .entered:
            guard hover == nil, let names = change.names, !names.isEmpty else { return }
            try? FileManager.default.createDirectory(at: ServerSession.dropFolder, withIntermediateDirectories: true)
            var files: [URL] = []
            for name in names {
                let url = unusedName(for: name)
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return }
                files.append(url)
            }
            hover = (change.dropID, files)
            hoverReleased = false
            server.holdingDrag = true
            let bundleID = request?.appBundleID
            if let bundleID { open(bundleID) }
            DispatchQueue.main.async { [weak self] in
                DropPerformer.begin(files, at: point) { accepted in
                    self?.server.queue.async { self?.dragEnded(files, accepted: accepted, bundleID: bundleID) }
                }
            }
        case .moved:
            guard hover?.dropID == change.dropID else { return }
            DispatchQueue.main.async { DropPerformer.move(to: point) }
        case .left:
            guard hover?.dropID == change.dropID else { return }
            DispatchQueue.main.async { DropPerformer.cancel() }
        }
    }

    /// The drag held here is over. Files that were let go but not taken are opened with a one-app
    /// viewer's app instead, as dropping them on its Dock icon would; files taken away again are removed.
    private func dragEnded(_ files: [URL], accepted: Bool, bundleID: String?) {
        let released = hoverReleased
        log("drag of \(files.count) file(s) ended: \(!released ? "taken away" : accepted ? "dropped and taken" : "dropped, not taken")")
        hover = nil
        hoverReleased = false
        server.holdingDrag = false
        try? incomingFile?.handle.close()
        incomingFile = nil
        if !released {
            files.forEach { try? FileManager.default.removeItem(at: $0) }
        } else if !accepted, let bundleID {
            DispatchQueue.main.async {
                guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
                NSWorkspace.shared.open(files, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    /// Writes a piece of a dropped file into the place made for it; once the last file is whole, lets
    /// the drag go where the viewer did.
    private func receive(_ chunk: FileChunk, _ bytes: Data) {
        guard let hover, hover.dropID == chunk.dropID, chunk.fileIndex < hover.files.count, let injector else { return }
        let key = "\(chunk.dropID)/\(chunk.fileIndex)"
        if incomingFile?.key != key {
            try? incomingFile?.handle.close()
            incomingFile = nil
            guard let handle = try? FileHandle(forWritingTo: hover.files[chunk.fileIndex]) else { return }
            incomingFile = (key, handle)
        }
        try? incomingFile?.handle.write(contentsOf: bytes)
        guard chunk.endsFile else { return }
        try? incomingFile?.handle.close()
        incomingFile = nil
        guard chunk.fileIndex >= chunk.fileCount - 1 else { return }
        hoverReleased = true
        var place = InputEvent(kind: .mouseMove)
        place.x = chunk.x
        place.y = chunk.y
        let point = injector.desktopPoint(place)
        DispatchQueue.main.async { DropPerformer.release(at: point) }
    }

    /// A place in the drop folder for a file of this name that does not replace one already there.
    private func unusedName(for name: String) -> URL {
        let clean = URL(fileURLWithPath: name).lastPathComponent
        let base = (clean as NSString).deletingPathExtension
        let ending = (clean as NSString).pathExtension
        var candidate = ServerSession.dropFolder.appendingPathComponent(clean)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = ServerSession.dropFolder.appendingPathComponent(ending.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ending)")
            number += 1
        }
        return candidate
    }

    /// Opens an app on this Mac, or brings it to the front if it is already open.
    private func open(_ bundleID: String) {
        DispatchQueue.main.async {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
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
        // Even with a monitor or a KVM attached, the viewer gets a display made for it; the monitor
        // shows the same picture meanwhile.
        Displays.mirrorMonitors(onto: displayID)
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
