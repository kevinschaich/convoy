import AVFoundation
import CoreMedia
import Foundation
import Network
import VideoToolbox

/// One viewer's link to one server: connects (trying each known address), asks for a stream, decodes it
/// on the GPU and hands the pictures to a renderer. Reconnects by itself. Callbacks arrive on the main queue.
final class ViewerConnection {
    enum State {
        case connecting
        case connected(Hello)
        case disconnected(String)
    }

    struct Stats {
        var framesPerSecond = 0.0
        var megabitsPerSecond = 0.0
        var latencyMilliseconds = 0.0
        var decodeMilliseconds = 0.0
        var encodeMilliseconds = 0.0
        /// Frames the server skipped because the network was behind, since the stream began.
        var serverDroppedFrames = 0
        /// Frames that never arrived or could not be decoded, since the stream began.
        var lostFrames = 0
        /// The longest wait between two frames this second: as the server captured them, and as they arrived.
        var longestCaptureGapMilliseconds = 0.0
        var longestArrivalGapMilliseconds = 0.0
        /// Gaps this second longer than one and a half frame times, at capture and on arrival.
        var captureStutters = 0
        var arrivalStutters = 0
        var pathName = ""
    }

    var onState: ((State) -> Void)?
    var onStream: ((StreamDescription) -> Void)?
    var onStats: ((Stats) -> Void)?
    var onNotice: ((String) -> Void)?
    var onClipboard: ((Data) -> Void)?
    /// Sound, on the connection's own queue so it is not held up by the main thread.
    var onAudio: ((Data) -> Void)?
    /// Asked on connecting, with "wired" or "Wi-Fi": true to measure what the connection carries
    /// before starting the picture. Called on the connection's queue.
    var shouldMeasureSpeed: ((String) -> Bool)?
    /// The certificate the server must show, if one is known for it. Called on the connection's queue.
    var trustedCertificate: (() -> String?)?
    /// Called once connected, with the certificate the server showed.
    var onCertificate: ((String) -> Void)?
    /// Megabits a second so far while measuring, then the result with `finished` true.
    var onSpeed: ((_ megabitsPerSecond: Double, _ pathName: String, _ finished: Bool) -> Void)?
    /// The server's display was switched to another size from the server's own settings.
    var onDisplayChanged: ((DisplayChange) -> Void)?
    /// Whether the server's screen is locked, each time that changes.
    var onLockState: ((Bool) -> Void)?
    /// Files are being dragged on the server and can be taken.
    var onDragOffer: (([RemoteFile]) -> Void)?
    /// Files being fetched from the server: where each is being written and who to tell.
    private var fetches: [String: (handle: FileHandle, completion: (Bool) -> Void)] = [:]
    /// The app now in front on the server.
    var onFrontApp: ((RemoteApp) -> Void)?
    /// Called when another viewer took the server; this connection then waits for `reconnect()`.
    var onTakenOver: (() -> Void)?
    var renderer: AVSampleBufferVideoRenderer?
    /// Every decoded picture, on the decoder's thread. For tests that have no window.
    var onImage: ((CVImageBuffer) -> Void)?

    private let queue = DispatchQueue(label: "convoy.viewer", qos: .userInteractive)
    private let endpointProvider: () -> [NWEndpoint]
    private var request: StreamRequest
    private var link: Link?
    private var endpoints: [(endpoint: NWEndpoint, wiredOnly: Bool)] = []
    /// "wired" or "Wi-Fi": how the current connection reaches the server.
    private(set) var pathName = ""
    private var stopped = false
    private var parked = false
    private var speedTestStart: UInt64 = 0
    private var speedTestBytes = 0
    private var speedTestLastReport: UInt64 = 0
    private var greeted = false
    private var statsTimer: DispatchSourceTimer?
    /// Reports of this viewer's own queues being held up.

    private var format: CMFormatDescription?
    private var decoder: VTDecompressionSession?
    private var displayFormat: CMFormatDescription?
    private var awaitingKeyframe = true

    private let statsLock = NSLock()
    private var frameCount = 0
    private var byteCount = 0
    private var latencyNanosecondsTotal = 0.0
    private var decodeNanosecondsTotal = 0.0
    private var encodeMicrosecondsTotal = 0.0
    private var serverDroppedFrames = 0
    private var lostFrames = 0
    private var lastCaptureNanoseconds: UInt64 = 0
    private var lastArrivalNanoseconds: UInt64 = 0
    private var longestCaptureGap: UInt64 = 0
    private var longestArrivalGap: UInt64 = 0
    private var captureStutters = 0
    private var arrivalStutters = 0
    private var frameIntervalNanoseconds: UInt64 = 8_333_333
    private var expectedIndex: UInt64?
    private var clockOffsetNanoseconds: Double?
    private var bestRoundTripNanoseconds = Double.infinity

    init(request: StreamRequest, endpoints: @escaping () -> [NWEndpoint]) {
        self.request = request
        self.endpointProvider = endpoints
    }

    func start() {
        WiredNetwork.startWatching()
        queue.asyncAfter(deadline: .now() + 0.2) {
            self.startStatsTimer()
            self.connectNext()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.statsTimer?.cancel()
            self.link?.close("viewer closed")
            self.link = nil
            self.failFetches()
            self.speedTestStart = 0
            self.tearDownDecoder()
        }
    }

    /// Connects again after another viewer took over.
    func reconnect() {
        queue.async {
            guard self.parked, !self.stopped else { return }
            self.parked = false
            self.endpoints = []
            self.connectNext()
        }
    }

    /// Measures the connection again; the picture pauses for about two seconds.
    func measureSpeed() {
        queue.async {
            guard self.greeted, self.speedTestStart == 0 else { return }
            self.startSpeedTest()
        }
    }

    /// Takes a request the server has already applied, without sending it.
    func remember(_ request: StreamRequest) {
        queue.async { self.request = request }
    }

    private func startSpeedTest() {
        speedTestStart = hostClockNanoseconds()
        speedTestBytes = 0
        speedTestLastReport = speedTestStart
        var payload = Data()
        payload.appendBigEndian(UInt32(1800))
        link?.send(.speedTest, payload)
    }

    /// The first 300 ms are left out: the connection is still speeding up.
    private func speedTestRate(now: UInt64) -> Double {
        let measuredNanoseconds = Double(now) - Double(speedTestStart) - 300_000_000
        guard measuredNanoseconds > 0 else { return 0 }
        return Double(speedTestBytes) * 8 / (measuredNanoseconds / 1e9) / 1_000_000
    }

    func configure(_ request: StreamRequest) {
        queue.async {
            guard request != self.request else { return }
            self.request = request
            if self.greeted, self.speedTestStart == 0 { self.link?.send(.configure, encodeJSON(request)) }
        }
    }

    func send(_ event: InputEvent) {
        queue.async {
            guard self.greeted else { return }
            self.link?.send(.input, encodeJSON(event))
        }
    }

    /// Fetches a file the server offered and writes it to a place on this Mac. `completion` says
    /// whether the whole file arrived; it may run on any queue.
    func fetch(_ file: RemoteFile, to destination: URL, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard self.greeted, let link = self.link, FileManager.default.createFile(atPath: destination.path, contents: nil),
                let handle = try? FileHandle(forWritingTo: destination)
            else {
                completion(false)
                return
            }
            let transferID = UUID().uuidString
            self.fetches[transferID] = (handle, completion)
            link.send(.fileRequest, encodeJSON(FileRequest(transferID: transferID, fileID: file.id)))
        }
    }

    /// The connection went away: what was being fetched will not finish.
    private func failFetches() {
        for fetch in fetches.values {
            try? fetch.handle.close()
            fetch.completion(false)
        }
        fetches = [:]
    }

    /// Says that files are being held over the picture, moved, or taken away again.
    func send(_ hover: FileHover) {
        queue.async {
            if self.greeted { self.link?.send(.fileHover, encodeJSON(hover)) }
        }
    }

    /// Sends files dropped on the picture, to be dropped at the same place on the server. One piece
    /// goes out at a time, the next only when the last has left, so input sent meanwhile is not held
    /// up behind a large file. `completion` runs on the main queue.
    func sendFiles(_ files: [URL], dropID: String, x: Double, y: Double, completion: @escaping () -> Void) {
        queue.async {
            self.sendPiece(of: files, fileIndex: 0, handle: nil, dropID: dropID, x: x, y: y, completion: completion)
        }
    }

    private func sendPiece(
        of files: [URL], fileIndex: Int, handle: FileHandle?, dropID: String, x: Double, y: Double,
        completion: @escaping () -> Void
    ) {
        guard greeted, let link, fileIndex < files.count else {
            try? handle?.close()
            DispatchQueue.main.async(execute: completion)
            return
        }
        guard let reading = handle ?? (try? FileHandle(forReadingFrom: files[fileIndex])) else {
            // A file that cannot be read is left out; the rest still go.
            sendPiece(of: files, fileIndex: fileIndex + 1, handle: nil, dropID: dropID, x: x, y: y, completion: completion)
            return
        }
        let bytes = (try? reading.read(upToCount: 1_000_000)) ?? Data()
        let endsFile = bytes.count < 1_000_000
        let chunk = FileChunk(
            dropID: dropID, name: files[fileIndex].lastPathComponent, fileIndex: fileIndex, fileCount: files.count,
            endsFile: endsFile, x: x, y: y)
        if endsFile { try? reading.close() }
        link.send(.fileChunk, chunk.encoded(with: bytes)) { [weak self] in
            self?.queue.async {
                self?.sendPiece(
                    of: files, fileIndex: endsFile ? fileIndex + 1 : fileIndex, handle: endsFile ? nil : reading,
                    dropID: dropID, x: x, y: y, completion: completion)
            }
        }
    }

    /// Asks the server for a whole new picture, as it sends one only when the screen changes.
    func requestPicture() {
        queue.async {
            if self.greeted { self.link?.send(.keyframeRequest) }
        }
    }

    /// Has the server type this password at its lock screen.
    func unlock(with password: String) {
        queue.async {
            if self.greeted { self.link?.send(.unlock, Data(password.utf8)) }
        }
    }

    /// From a one-app window that has come to the front: bring its app to the front on the server.
    func activateApp() {
        queue.async {
            if self.greeted { self.link?.send(.activate) }
        }
    }

    func sendClipboard(_ data: Data) {
        queue.async {
            if self.greeted { self.link?.send(.clipboard, data) }
        }
    }

    // MARK: connecting

    private func connectNext() {
        guard !stopped, !parked, link == nil else { return }
        if endpoints.isEmpty {
            // Every address over the wire first, when this Mac has one; then over anything.
            let known = endpointProvider()
            endpoints = (WiredNetwork.isAvailable ? known.map { ($0, true) } : []) + known.map { ($0, false) }
        }
        guard !endpoints.isEmpty else {
            report(.disconnected("not reachable"))
            queue.asyncAfter(deadline: .now() + 2) { self.connectNext() }
            return
        }
        let route = endpoints.removeFirst()
        greeted = false
        report(.connecting)

        let link = Link(to: route.endpoint, queue: queue, wiredOnly: route.wiredOnly, expecting: trustedCertificate?())
        self.link = link
        link.onMessage = { [weak self, weak link] kind, data in
            guard let self, let link, self.link === link else { return }
            self.handle(kind, data)
        }
        link.onClosed = { [weak self, weak link] reason in
            guard let self, let link, self.link === link else { return }
            self.link = nil
            self.failFetches()
            self.tearDownDecoder()
            // A server showing a different certificate is said so, and tried again only now and then:
            // its other addresses would only show the same.
            if link.peer.wasRefused {
                self.greeted = false
                self.endpoints = []
                self.report(.disconnected(reason))
                self.queue.asyncAfter(deadline: .now() + 5) { self.connectNext() }
                return
            }
            if self.greeted, !self.parked { self.report(.disconnected(reason)) }
            let wasGreeted = self.greeted
            self.greeted = false
            // An address that never answered: try the next one at once. A dropped stream: start over shortly.
            let delay = wasGreeted || self.endpoints.isEmpty ? 1.5 : 0
            if wasGreeted { self.endpoints = [] }
            self.queue.asyncAfter(deadline: .now() + delay) { self.connectNext() }
        }
        link.start()
        queue.asyncAfter(deadline: .now() + 4) { [weak self, weak link] in
            guard let self, let link, self.link === link, !self.greeted else { return }
            link.close("no answer")
        }
    }

    private func handle(_ kind: MessageKind, _ data: Data) {
        switch kind {
        case .hello:
            guard let hello = decodeJSON(Hello.self, data) else { return }
            greeted = true
            pathName = link?.pathName ?? ""
            endpoints = []
            resetStreamCounters()
            sendPing()
            if let certificate = link?.peer.fingerprint { DispatchQueue.main.async { self.onCertificate?(certificate) } }
            report(.connected(hello))
            if shouldMeasureSpeed?(pathName) == true {
                startSpeedTest()
            } else {
                link?.send(.configure, encodeJSON(request))
            }
        case .stream:
            guard let description = decodeJSON(StreamDescription.self, data) else { return }
            resetStreamCounters()
            awaitingKeyframe = true
            statsLock.lock()
            frameIntervalNanoseconds = 1_000_000_000 / UInt64(max(description.framesPerSecond, 1))
            lastCaptureNanoseconds = 0
            statsLock.unlock()
            DispatchQueue.main.async { self.onStream?(description) }
        case .videoFormat:
            guard let format = ParameterSets.decode(data) else { return }
            if self.format.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: format) }) ?? true {
                self.format = format
                makeDecoder(format)
            }
        case .videoFrame:
            decode(data)
        case .clipboard:
            DispatchQueue.main.async { self.onClipboard?(data) }
        case .notice:
            guard let notice = decodeJSON(Notice.self, data) else { return }
            if notice.takenOver == true {
                parked = true
                DispatchQueue.main.async { self.onTakenOver?() }
                return
            }
            DispatchQueue.main.async { self.onNotice?(notice.message) }
        case .speedData:
            let now = hostClockNanoseconds()
            if now - speedTestStart > 300_000_000 { speedTestBytes += data.count + 5 }
            if now - speedTestLastReport > 150_000_000 {
                speedTestLastReport = now
                let rate = speedTestRate(now: now)
                let path = pathName
                DispatchQueue.main.async { self.onSpeed?(rate, path, false) }
            }
        case .speedTest:
            let rate = speedTestRate(now: hostClockNanoseconds())
            let path = pathName
            speedTestStart = 0
            DispatchQueue.main.async { self.onSpeed?(rate, path, true) }
            link?.send(.configure, encodeJSON(request))
        case .displayChanged:
            guard let change = decodeJSON(DisplayChange.self, data) else { return }
            DispatchQueue.main.async { self.onDisplayChanged?(change) }
        case .lockState:
            guard let state = decodeJSON(LockState.self, data) else { return }
            DispatchQueue.main.async { self.onLockState?(state.locked) }
        case .dragOffer:
            guard let files = decodeJSON([RemoteFile].self, data) else { return }
            DispatchQueue.main.async { self.onDragOffer?(files) }
        case .fileData:
            guard let (chunk, bytes) = FileChunk.decode(data), let fetch = fetches[chunk.dropID] else { return }
            try? fetch.handle.write(contentsOf: bytes)
            guard chunk.endsFile else { return }
            try? fetch.handle.close()
            fetches[chunk.dropID] = nil
            fetch.completion(chunk.failed != true)
        case .frontApp:
            guard let app = decodeJSON(RemoteApp.self, data) else { return }
            DispatchQueue.main.async { self.onFrontApp?(app) }
        case .audio:
            onAudio?(data)
        case .pong:
            handlePong(data)
        default:
            break
        }
    }

    private func report(_ state: State) {
        DispatchQueue.main.async { self.onState?(state) }
    }

    // MARK: clock

    private func sendPing() {
        var payload = Data()
        payload.appendBigEndian(hostClockNanoseconds())
        link?.send(.ping, payload)
    }

    /// The two Macs' clocks differ; the reply with the shortest round trip gives the best estimate of by how much.
    private func handlePong(_ data: Data) {
        guard data.count >= 16 else { return }
        let sent = Double(data.readBigEndian(at: 0) as UInt64)
        let serverTime = Double(data.readBigEndian(at: 8) as UInt64)
        let received = Double(hostClockNanoseconds())
        let roundTrip = received - sent
        guard roundTrip >= 0, roundTrip <= bestRoundTripNanoseconds * 1.5 else { return }
        statsLock.lock()
        bestRoundTripNanoseconds = min(bestRoundTripNanoseconds, roundTrip)
        clockOffsetNanoseconds = serverTime - (sent + received) / 2
        statsLock.unlock()
    }

    // MARK: decoding

    private func makeDecoder(_ format: CMFormatDescription) {
        tearDownDecoder(keepFormat: true)
        // The simulator has no hardware decoder of its own, so it may use a software one; a real
        // device must decode in hardware.
        #if targetEnvironment(simulator)
        let specification = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
        #else
        let specification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        #endif
        let attributes = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
            // One plain format for every stream, which the renderer can read directly. Left to itself
            // the decoder hands out packed frames that only the system's own video layer understands.
            kCVPixelBufferPixelFormatTypeKey: MetalVideoRenderer.pixelFormat,
        ] as CFDictionary
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: specification,
            imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let session = created else {
            DispatchQueue.main.async { self.onNotice?("this device could not start its hardware HEVC decoder (status \(status))") }
            return
        }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decoder = session
        awaitingKeyframe = true
    }

    private func tearDownDecoder(keepFormat: Bool = false) {
        if let decoder {
            VTDecompressionSessionInvalidate(decoder)
        }
        decoder = nil
        displayFormat = nil
        if !keepFormat { format = nil }
    }

    private func decode(_ payload: Data) {
        guard let header = FrameHeader(payload), let format, let decoder else { return }
        let arrivalNanoseconds = hostClockNanoseconds()

        statsLock.lock()
        if let expectedIndex, header.index > expectedIndex { lostFrames += Int(header.index - expectedIndex) }
        expectedIndex = header.index + 1
        if lastCaptureNanoseconds != 0, header.captureNanoseconds > lastCaptureNanoseconds {
            let captureGap = header.captureNanoseconds - lastCaptureNanoseconds
            let arrivalGap = arrivalNanoseconds - lastArrivalNanoseconds
            longestCaptureGap = max(longestCaptureGap, captureGap)
            longestArrivalGap = max(longestArrivalGap, arrivalGap)
            if captureGap > frameIntervalNanoseconds * 3 / 2 { captureStutters += 1 }
            if arrivalGap > frameIntervalNanoseconds * 3 / 2 { arrivalStutters += 1 }
        }
        lastCaptureNanoseconds = header.captureNanoseconds
        lastArrivalNanoseconds = arrivalNanoseconds
        serverDroppedFrames = Int(header.droppedFrameCount)
        statsLock.unlock()

        if awaitingKeyframe {
            guard header.isKeyframe else {
                link?.send(.keyframeRequest)
                return
            }
            awaitingKeyframe = false
        }

        let videoByteCount = payload.count - FrameHeader.byteCount
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: videoByteCount,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: videoByteCount, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block
        else { return }
        payload.withUnsafeBytes { bytes in
            _ = CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!.advanced(by: FrameHeader.byteCount), blockBuffer: block,
                offsetIntoDestination: 0, dataLength: videoByteCount)
        }
        var sample: CMSampleBuffer?
        var sampleSize = videoByteCount
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(header.index), timescale: 1000),
            decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize, sampleBufferOut: &sample) == noErr, let sample
        else { return }

        let status = VTDecompressionSessionDecodeFrame(
            decoder, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
        ) { [weak self] status, _, image, _, _ in
            guard let self else { return }
            guard status == noErr, let image else {
                self.statsLock.lock()
                self.lostFrames += 1
                self.statsLock.unlock()
                self.queue.async {
                    self.awaitingKeyframe = true
                    self.link?.send(.keyframeRequest)
                }
                return
            }
            let doneNanoseconds = hostClockNanoseconds()
            self.statsLock.lock()
            self.frameCount += 1
            self.byteCount += videoByteCount
            self.decodeNanosecondsTotal += Double(doneNanoseconds - arrivalNanoseconds)
            self.encodeMicrosecondsTotal += Double(header.encodeMicroseconds)
            if let offset = self.clockOffsetNanoseconds {
                self.latencyNanosecondsTotal += Double(doneNanoseconds) + offset - Double(header.captureNanoseconds)
            }
            self.statsLock.unlock()
            self.present(image)
        }
        if status != noErr {
            awaitingKeyframe = true
            link?.send(.keyframeRequest)
        }
    }

    private func present(_ image: CVImageBuffer) {
        onImage?(image)
        if let renderer { FramePresenter.show(image, on: renderer, format: &displayFormat) }
    }

    // MARK: stats

    private func resetStreamCounters() {
        statsLock.lock()
        expectedIndex = nil
        lostFrames = 0
        serverDroppedFrames = 0
        statsLock.unlock()
    }

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.greeted { self.sendPing() }
            self.statsLock.lock()
            let frames = Double(max(self.frameCount, 1))
            let stats = Stats(
                framesPerSecond: Double(self.frameCount),
                megabitsPerSecond: Double(self.byteCount) * 8 / 1_000_000,
                latencyMilliseconds: self.latencyNanosecondsTotal / frames / 1_000_000,
                decodeMilliseconds: self.decodeNanosecondsTotal / frames / 1_000_000,
                encodeMilliseconds: self.encodeMicrosecondsTotal / frames / 1000,
                serverDroppedFrames: self.serverDroppedFrames, lostFrames: self.lostFrames,
                longestCaptureGapMilliseconds: Double(self.longestCaptureGap) / 1e6,
                longestArrivalGapMilliseconds: Double(self.longestArrivalGap) / 1e6,
                captureStutters: self.captureStutters, arrivalStutters: self.arrivalStutters,
                pathName: self.pathName)
            self.longestCaptureGap = 0
            self.longestArrivalGap = 0
            self.captureStutters = 0
            self.arrivalStutters = 0
            self.frameCount = 0
            self.byteCount = 0
            self.latencyNanosecondsTotal = 0
            self.decodeNanosecondsTotal = 0
            self.encodeMicrosecondsTotal = 0
            self.statsLock.unlock()
            DispatchQueue.main.async { self.onStats?(stats) }
        }
        timer.resume()
        statsTimer = timer
    }
}
