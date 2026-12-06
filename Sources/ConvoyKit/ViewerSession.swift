import AVFoundation
import CoreMedia
import Foundation

/// A viewer's session with one server, the same on a Mac, an iPhone and an iPad. It connects, holds
/// the server to the certificate it showed the first time, plays its sound, mirrors the clipboard,
/// types a saved password at its lock screen and says in words what is going on. The window or screen
/// around it shows the picture, offers the settings and passes input on. Use from the main queue.
/// What a drag of files over the picture is doing. Places are 0–1 from the picture's top-left.
enum FileDrag {
    case entered(id: String, names: [String], x: Double, y: Double)
    case moved(id: String, x: Double, y: Double)
    case left(id: String)
    case dropped(id: String, files: [URL], x: Double, y: Double)
}

final class ViewerSession {
    let server: KnownServer
    var settings: ViewerSettings
    /// The stream to ask for, made from the settings and the screen the picture is shown on.
    var request: () -> StreamRequest = { StreamRequest(mode: .display, pixelWidth: 0, pixelHeight: 0, framesPerSecond: 60) }
    /// The name of the display the picture is made for, which a size chosen on the server is kept under.
    var displayName: () -> String? = { nil }
    /// One line about the session for a log.
    var log: (String) -> Void = { _ in }

    /// Called whenever `status`, `hostName`, `isEncrypted` or `readings` changes.
    var onChange: (() -> Void)?
    /// A new stream began, with the picture's size.
    var onStream: ((StreamDescription) -> Void)?
    /// Files are being dragged on the server and can be taken.
    var onDragOffer: (([RemoteFile]) -> Void)?

    /// What is going on when there is no picture; empty while the stream runs.
    var status = "Connecting…" {
        didSet { if status != oldValue { onChange?() } }
    }
    /// The server's name as it gave it.
    private(set) var hostName: String
    /// True once the server's certificate was checked, so the connection is encrypted.
    private(set) var isEncrypted = false
    /// Whether the server last said its screen is locked.
    private(set) var isLocked = false
    /// The app in front on the server, as last reported, with its icon.
    private(set) var frontApp: RemoteApp?
    private(set) var stream: StreamDescription?
    private(set) var readings = StreamReadings()
    /// True after another viewer took the server, until this one asks for it back.
    private(set) var takenOver = false
    /// False for a window showing one app, which never types the login password.
    var unlocksScreen = true

    private(set) var connection: ViewerConnection?
    private var pacer: FramePacer?
    private let audio = AudioPlayer()
    private var clipboard: ClipboardSync?

    init(server: KnownServer, settings: ViewerSettings? = nil) {
        self.server = server
        self.settings = settings ?? ViewerSettings.load(for: server.id)
        hostName = server.name
    }

    /// The line under the server's name: what is going on, or else the stream's numbers.
    var subtitle: String {
        guard status.isEmpty else { return status }
        return readings.pixelWidth > 0 ? readings.summary : ""
    }

    /// True while there is no picture to look at, or it has stopped: the status is then worth showing
    /// over the middle of the picture, not only under the name.
    var isWaiting: Bool {
        !status.isEmpty && (stream == nil || takenOver || status.hasPrefix("Disconnected"))
    }

    /// "wired" or "Wi-Fi": how the connection reaches the server.
    var pathName: String { connection?.pathName ?? "" }

    /// What the connection carried when last measured, for the quality menu.
    var measuredMegabitsPerSecond: Double? {
        ViewerSettings.linkSpeed(for: server.id, path: pathName)
    }

    /// Connects and shows the picture with `renderer`, or with the system's video layer when this
    /// device has no Metal. `view` is the view the picture is in, whose display sets the refresh rate.
    func start(in view: PlatformView, renderer: MetalVideoRenderer?, fallback: AVSampleBufferVideoRenderer) {
        let id = server.id
        let connection = ViewerConnection.toServer(server, request: request())
        connection.onCertificate = { [weak self] certificate in
            ServerDirectory.shared.trust(certificate, for: id)
            self?.isEncrypted = true
            self?.onChange?()
        }
        let pacer: FramePacer
        if let renderer {
            pacer = FramePacer { [weak renderer] image in renderer?.render(image) }
        } else {
            var format: CMFormatDescription?
            pacer = FramePacer { image in FramePresenter.show(image, on: fallback, format: &format) }
        }
        pacer.start(in: view)
        connection.onImage = { [weak pacer] image in pacer?.push(image) }
        self.pacer = pacer
        connection.onState = { [weak self] state in self?.stateChanged(state) }
        connection.onStream = { [weak self] description in
            guard let self else { return }
            self.stream = description
            self.status = ""
            self.onStream?(description)
        }
        audio.isMuted = !settings.playsSound
        connection.onAudio = { [weak audio] data in audio?.play(data) }
        connection.shouldMeasureSpeed = { path in ViewerSettings.linkSpeed(for: id, path: path) == nil }
        connection.onSpeed = { [weak self] rate, path, finished in
            guard let self else { return }
            if finished {
                ViewerSettings.saveLinkSpeed(rate, for: id, path: path)
                self.log("connection speed over \(path): \(Int(rate)) Mbit/s")
            }
            self.status = String(
                format: finished ? "Connection carries %.0f Mbit/s over %@" : "Measuring connection… %.0f Mbit/s over %@",
                rate, path)
        }
        connection.onDisplayChanged = { [weak self] change in
            // Someone picked a size in the server's own Displays settings: take it as the choice here too.
            guard let self, let display = self.displayName() else { return }
            let size = DisplaySize(pointWidth: change.pointWidth, pointHeight: change.pointHeight, retina: change.retina)
            self.settings.sizeKeys[display] = size.key
            self.settings.save(for: id)
            self.connection?.remember(self.request())
            self.log("scaling changed on the server to \(size.key)")
        }
        connection.onFrontApp = { [weak self] app in self?.frontApp = app }
        connection.onDragOffer = { [weak self] files in self?.onDragOffer?(files) }
        connection.onLockState = { [weak self, weak connection] locked in
            guard let self else { return }
            self.isLocked = locked
            if !locked, self.status.hasPrefix("The saved password") { self.status = "" }
            guard locked, self.unlocksScreen, let password = SavedPasswords.password(for: id) else { return }
            connection?.unlock(with: password)
        }
        connection.onStats = { [weak self] stats in self?.show(stats) }
        connection.onTakenOver = { [weak self] in
            guard let self else { return }
            self.takenOver = true
            #if os(macOS)
            self.status = "Another viewer took over — click to reconnect"
            #else
            self.status = "Another viewer took over — tap to reconnect"
            #endif
            self.clipboard?.stop()
            self.log("another viewer took over")
        }
        connection.onNotice = { [weak self] message in self?.status = message }
        let clipboard = ClipboardSync { [weak self, weak connection] data in
            self?.log("clipboard sent to the server: \(data.count) bytes")
            connection?.sendClipboard(data)
        }
        connection.onClipboard = { [weak self, weak clipboard] data in
            self?.log("clipboard received from the server: \(data.count) bytes")
            clipboard?.receive(data)
        }
        self.clipboard = clipboard
        self.connection = connection
        connection.start()
    }

    func stop() {
        clipboard?.stop()
        audio.stop()
        pacer?.stop()
        connection?.stop()
        connection = nil
    }

    /// Input for the server. While another viewer has it, a press asks for it back instead.
    func send(_ event: InputEvent) {
        guard takenOver else {
            connection?.send(event)
            return
        }
        guard event.kind == .mouseDown else { return }
        takenOver = false
        status = "Connecting…"
        connection?.reconnect()
    }

    /// Saves the settings and asks the server for the stream they make.
    func apply() {
        settings.save(for: server.id)
        audio.isMuted = !settings.playsSound
        if !settings.playsSound { audio.stop() }
        connection?.configure(request())
    }

    /// Asks again for the current request, after the screen the picture is on changed.
    func refreshRequest() {
        connection?.configure(request())
    }

    func measureSpeed() {
        connection?.measureSpeed()
    }

    // MARK: files

    /// Files held over the picture, then dropped or taken away. The server holds a drag of its own over
    /// the same place, so the app there shows where they would land, and drops them where they are let go.
    func handle(_ drag: FileDrag, sent: @escaping () -> Void = {}) {
        guard let connection, !takenOver else { return }
        switch drag {
        case .entered(let id, let names, let x, let y):
            connection.send(FileHover(dropID: id, phase: .entered, names: names, x: x, y: y))
        case .moved(let id, let x, let y):
            connection.send(FileHover(dropID: id, phase: .moved, x: x, y: y))
        case .left(let id):
            connection.send(FileHover(dropID: id, phase: .left, x: 0, y: 0))
        case .dropped(let id, let files, let x, let y):
            if status.isEmpty {
                status = files.count == 1 ? "Sending \(files[0].lastPathComponent)…" : "Sending \(files.count) files…"
            }
            connection.sendFiles(files, dropID: id, x: x, y: y) { [weak self] in
                sent()
                guard let self, self.status.hasPrefix("Sending ") else { return }
                self.status = ""
            }
        }
    }

    /// Fetches a file the server offered to a place on this device. `finished` says whether it arrived
    /// and may run on any queue.
    func fetch(_ file: RemoteFile, to destination: URL, finished: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            if self.status.isEmpty { self.status = "Receiving \(file.name)…" }
        }
        guard let connection else {
            finished(false)
            return
        }
        connection.fetch(file, to: destination) { [weak self] arrived in
            DispatchQueue.main.async {
                if self?.status.hasPrefix("Receiving ") == true { self?.status = "" }
            }
            finished(arrived)
        }
    }

    /// The files being dragged on the server are being taken out of the picture, so the drag there is
    /// called off, as a person would with Escape, and the button it thinks is held is let go.
    func callOffServerDrag() {
        var escape = InputEvent(kind: .keyDown)
        escape.keyCode = 53
        connection?.send(escape)
        escape.kind = .keyUp
        connection?.send(escape)
        connection?.send(InputEvent(kind: .mouseUp))
    }

    var hasSavedPassword: Bool { SavedPasswords.has(server.id) }

    /// Keeps the server's login password in the keychain and types it now if the screen is locked.
    /// False if the keychain would not take it.
    func rememberPassword(_ password: String) -> Bool {
        guard SavedPasswords.save(password, for: server.id, serverName: hostName) else {
            status = "The password could not be saved in the keychain"
            return false
        }
        if isLocked { connection?.unlock(with: password) }
        return true
    }

    func forgetPassword() {
        SavedPasswords.remove(for: server.id)
    }

    private func stateChanged(_ state: ViewerConnection.State) {
        switch state {
        case .connecting:
            status = "Connecting…"
            isEncrypted = false
            onChange?()
        case .connected(let hello):
            hostName = hello.name
            status = ""
            onChange?()
            ServerDirectory.shared.remember(server.id)
            clipboard?.stop()
            clipboard?.start(sendCurrent: true)
        case .disconnected(let reason):
            isEncrypted = false
            status = "Disconnected: \(reason)"
            onChange?()
            clipboard?.stop()
        }
    }

    private func show(_ stats: ViewerConnection.Stats) {
        guard let stream, status.isEmpty else { return }
        let paced = pacer?.takeCounts() ?? (shown: 0, skipped: 0)
        readings = StreamReadings(
            pixelWidth: stream.pixelWidth, pixelHeight: stream.pixelHeight, framesPerSecond: stats.framesPerSecond,
            megabitsPerSecond: stats.megabitsPerSecond, bitsPerColor: stream.bitsPerColor,
            highDynamicRange: stream.highDynamicRange, droppedFrames: stats.serverDroppedFrames + stats.lostFrames,
            pathName: stats.pathName)
        onChange?()
        log(String(
            format: "%@ | shown %d, skipped late %d | delay %.0f ms | display %.0f Hz%@ | encode %.1f ms | decode %.1f ms"
                + " | longest gap: capture %.0f ms, arrival %.0f ms | stutters: capture %d, arrival %d"
                + " | server skipped %d | lost %d",
            readings.summary, paced.shown, paced.skipped, stats.latencyMilliseconds, stream.displayRefreshHertz,
            stream.usesVirtualDisplay ? " virtual" : "", stats.encodeMilliseconds, stats.decodeMilliseconds,
            stats.longestCaptureGapMilliseconds, stats.longestArrivalGapMilliseconds, stats.captureStutters,
            stats.arrivalStutters, stats.serverDroppedFrames, stats.lostFrames))
    }
}

extension ViewerConnection {
    /// A connection to a server found or remembered in the directory, held to its certificate.
    static func toServer(_ server: KnownServer, request: StreamRequest) -> ViewerConnection {
        let id = server.id
        let fixed = server.addresses.compactMap(ServerDirectory.endpoint)
        let connection = ViewerConnection(request: request) {
            let known = DispatchQueue.main.sync { ServerDirectory.shared.endpoints(for: id) }
            return known.isEmpty ? fixed : known
        }
        connection.trustedCertificate = { DispatchQueue.main.sync { ServerDirectory.shared.trustedCertificate(for: id) } }
        connection.onCertificate = { certificate in ServerDirectory.shared.trust(certificate, for: id) }
        return connection
    }

    /// A small, slow picture of a server's main display for a tile, which changes nothing on the server.
    static func preview(of server: KnownServer) -> ViewerConnection {
        toServer(server, request: StreamRequest(mode: .preview, pixelWidth: 640, pixelHeight: 400, framesPerSecond: 10))
    }
}
