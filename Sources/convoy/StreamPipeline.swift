import CoreAudio
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

enum PipelineError: Error, CustomStringConvertible {
    case displayNotFound(CGDirectDisplayID)
    case appNotFound(String)

    var description: String {
        switch self {
        case .displayNotFound(let id): return "display \(id) is not available for capture"
        case .appNotFound(let bundleID): return "\(bundleID) did not open"
        }
    }
}

/// Captures one display on the GPU, encodes each changed frame as hardware HEVC and sends it down a link.
final class StreamPipeline: NSObject, SCStreamOutput, SCStreamDelegate {
    private let displayID: CGDirectDisplayID
    private let settings: EncoderSettings
    private let link: Link
    private let onStopped: (String) -> Void
    private let sendsAudio: Bool
    /// Set to capture only this app's windows on the display.
    private let appBundleID: String?
    /// Set to capture only this part of the display, in points from its top-left.
    private var sourceRect: CGRect?
    private var configuration: SCStreamConfiguration?
    private let audioQueue = DispatchQueue(label: "convoy.capture.audio", qos: .userInteractive)
    private let captureQueue = DispatchQueue(label: "convoy.capture", qos: .userInteractive)

    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var colorConverter: VTPixelTransferSession?
    private var colorFramePool: CVPixelBufferPool?
    private let lock = NSLock()
    private var stopped = false
    private var needsKeyframe = true
    private var frameIndex: UInt64 = 0
    private var droppedFrameCount: UInt32 = 0
    private var sentBytesPerSecond = 0.0
    private var lastSendNanoseconds: UInt64 = 0

    init(
        displayID: CGDirectDisplayID, settings: EncoderSettings, link: Link, sendsAudio: Bool,
        appBundleID: String? = nil, sourceRect: CGRect? = nil, onStopped: @escaping (String) -> Void
    ) {
        self.appBundleID = appBundleID
        self.sourceRect = sourceRect
        self.displayID = displayID
        self.settings = settings
        self.link = link
        self.onStopped = onStopped
        self.sendsAudio = sendsAudio
    }

    func start(completion: @escaping (Error?) -> Void) {
        Task {
            do {
                let display = try await findDisplay()
                // High dynamic range: ScreenCaptureKit's own preset for sending to another HDR display.
                // It delivers 10-bit frames with full colour resolution in Display P3 with the PQ tone
                // curve, which is exactly what the encoder takes, so nothing is converted on the way.
                let configuration = settings.highDynamicRange
                    ? SCStreamConfiguration(preset: .captureHDRStreamCanonicalDisplay) : SCStreamConfiguration()
                configuration.width = settings.width
                configuration.height = settings.height
                // An interval of exactly one refresh makes ScreenCaptureKit discard frames that arrive a hair
                // early (93 of 120 measured). When the display already refreshes at the wanted rate, ask for
                // twice that and let the display set the pace; otherwise hold the wanted rate.
                let displayPacesCapture = Displays.refreshHertz(displayID) <= Double(settings.framesPerSecond) + 1
                configuration.minimumFrameInterval = CMTime(
                    value: 1, timescale: CMTimeScale(settings.framesPerSecond * (displayPacesCapture ? 2 : 1)))
                // Full colour needs the capture's own BGRA: ScreenCaptureKit's video formats already
                // halve the colour resolution.
                // Full colour takes the screen as it is: 10 bits a colour, in the display's own colour
                // space, so no levels are lost to a conversion before encoding.
                if !settings.highDynamicRange {
                    configuration.pixelFormat = settings.fullColorResolution
                        ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    configuration.colorSpaceName = settings.capturesDisplayP3
                        ? CGColorSpace.displayP3 : CGColorSpace.sRGB
                }
                configuration.queueDepth = 6
                if let sourceRect = currentSourceRect() { configuration.sourceRect = sourceRect }
                configuration.showsCursor = true
                if sendsAudio {
                    configuration.capturesAudio = true
                    configuration.sampleRate = 48_000
                    configuration.channelCount = 2
                    configuration.excludesCurrentProcessAudio = true
                }

                let session = try makeEncoderSession(settings)
                let filter: SCContentFilter
                if let appBundleID {
                    let app = try await findApplication(appBundleID)
                    filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
                } else {
                    filter = SCContentFilter(display: display, excludingWindows: [])
                }
                let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
                if sendsAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }

                guard adopt(stream, session, configuration) else {
                    VTCompressionSessionInvalidate(session)
                    return
                }
                try await stream.startCapture()
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    private func currentSourceRect() -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        return sourceRect
    }

    /// Follows the captured part of the display to a new place of the same size.
    func move(to rect: CGRect) {
        lock.lock()
        sourceRect = rect
        let stream = self.stream
        let configuration = self.configuration
        lock.unlock()
        guard let stream, let configuration else { return }
        configuration.sourceRect = rect
        stream.updateConfiguration(configuration) { _ in }
    }

    /// False when the pipeline was stopped while it was still starting.
    private func adopt(_ stream: SCStream, _ session: VTCompressionSession, _ configuration: SCStreamConfiguration) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return false }
        self.configuration = configuration
        self.encoder = session
        self.stream = stream
        return true
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        let stream = self.stream
        let encoder = self.encoder
        self.stream = nil
        self.encoder = nil
        lock.unlock()
        guard !alreadyStopped else { return }
        // Wait for capture to let go of the display; a virtual display cannot be removed while it is captured.
        if let stream {
            let finished = DispatchSemaphore(value: 0)
            stream.stopCapture { _ in finished.signal() }
            _ = finished.wait(timeout: .now() + 2)
        }
        if let encoder { VTCompressionSessionInvalidate(encoder) }
    }

    func requestKeyframe() {
        lock.lock()
        needsKeyframe = true
        lock.unlock()
    }

    /// A display that was just created can take a moment to reach ScreenCaptureKit.
    private func findDisplay() async throws -> SCDisplay {
        for _ in 0..<15 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let display = content.displays.first(where: { $0.displayID == displayID }) { return display }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw PipelineError.displayNotFound(displayID)
    }

    /// An app that was just opened can take a few seconds to reach ScreenCaptureKit.
    private func findApplication(_ bundleID: String) async throws -> SCRunningApplication {
        for _ in 0..<30 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let app = content.applications.first(where: { $0.bundleIdentifier == bundleID }) { return app }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        throw PipelineError.appNotFound(bundleID)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let wasStopped = stopped
        lock.unlock()
        if !wasStopped { onStopped("capture stopped: \(error.localizedDescription)") }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            sendAudio(sampleBuffer)
            return
        }
        guard type == .screen, isCompleteFrame(sampleBuffer), let image = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        lock.lock()
        guard !stopped, let encoder else {
            lock.unlock()
            return
        }
        // With no bitrate cap the only brake is the network: skip a frame only when more than about
        // 150 ms of video is still waiting to leave this Mac, so delay never builds up.
        // The floor allows for one lossless keyframe, which can be several megabytes on its own.
        let backlogLimit = max(16_000_000, Int(sentBytesPerSecond * 0.15))
        if link.pendingByteCount > backlogLimit {
            droppedFrameCount &+= 1
            lock.unlock()
            return
        }
        let index = frameIndex
        frameIndex += 1
        let forceKeyframe = needsKeyframe
        needsKeyframe = false
        let dropped = droppedFrameCount
        lock.unlock()

        let encodeStartNanoseconds = hostClockNanoseconds()
        let captureNanoseconds = encodeStartNanoseconds
        let needsConversion = settings.fullColorResolution && !settings.highDynamicRange
        guard let frame = needsConversion ? fullColorFrame(from: image) : image else { return }
        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        // A frame counter, not the wall clock: with wall-clock stamps the encoder paces itself by the
        // gap since the previous frame and the first frame after an idle screen comes out late.
        let timestamp = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(settings.framesPerSecond))
        VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: frame, presentationTimeStamp: timestamp, duration: .invalid,
            frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, encoded in
            guard let self, status == noErr, let encoded else { return }
            let encodeMicroseconds = UInt32(min(UInt64(UInt32.max), (hostClockNanoseconds() - encodeStartNanoseconds) / 1000))
            self.send(encoded, index: index, captureNanoseconds: captureNanoseconds,
                      encodeMicroseconds: encodeMicroseconds, droppedFrameCount: dropped)
        }
    }

    /// Sends captured sound as 16-bit stereo. Uncompressed, so it adds no delay: about 1.5 Mbit/s.
    private func sendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard
            let format = CMSampleBufferGetFormatDescription(sampleBuffer),
            let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
            description.mFormatFlags & kAudioFormatFlagIsFloat != 0, description.mBitsPerChannel == 32
        else { return }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        let sourceChannels = Int(description.mChannelsPerFrame)
        guard frameCount > 0, sourceChannels > 0, link.pendingByteCount < 1_000_000 else { return }

        var listByteCount = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &listByteCount, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard listByteCount > 0 else { return }
        let listMemory = UnsafeMutableRawPointer.allocate(byteCount: listByteCount, alignment: 16)
        defer { listMemory.deallocate() }
        let list = listMemory.assumingMemoryBound(to: AudioBufferList.self)
        var retainedBlock: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listByteCount,
            blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &retainedBlock) == noErr
        else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let planar = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var payload = Data(count: 5 + frameCount * 2 * 2)
        payload.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(of: UInt32(description.mSampleRate).bigEndian, toByteOffset: 0, as: UInt32.self)
            bytes.storeBytes(of: UInt8(2), toByteOffset: 4, as: UInt8.self)
            let output = bytes.baseAddress!.advanced(by: 5).assumingMemoryBound(to: Int16.self)
            for channel in 0..<2 {
                let sourceChannel = min(channel, sourceChannels - 1)
                let buffer = planar ? buffers[min(sourceChannel, buffers.count - 1)] : buffers[0]
                guard let samples = buffer.mData?.assumingMemoryBound(to: Float32.self) else { continue }
                let stride = planar ? 1 : sourceChannels
                let offset = planar ? 0 : sourceChannel
                for frame in 0..<frameCount {
                    let sample = max(-1, min(1, samples[frame * stride + offset]))
                    output[frame * 2 + channel] = Int16(sample * 32767).littleEndian
                }
            }
        }
        link.send(.audio, payload)
    }

    /// Converts a captured 10-bit RGB frame to 10-bit 4:4:4 YCbCr on the GPU (about 1–2 ms). The
    /// encoder keeps colour at full resolution only when it is handed frames in that form; given RGB
    /// it halves it.
    private func fullColorFrame(from image: CVPixelBuffer) -> CVPixelBuffer? {
        if colorConverter == nil {
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &colorConverter)
            if let colorConverter {
                let tags: [CFString: CFString] = [
                    kVTPixelTransferPropertyKey_DestinationColorPrimaries: settings.capturesDisplayP3
                        ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2,
                    kVTPixelTransferPropertyKey_DestinationTransferFunction: kCVImageBufferTransferFunction_sRGB,
                    kVTPixelTransferPropertyKey_DestinationYCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                ]
                for (key, value) in tags { VTSessionSetProperty(colorConverter, key: key, value: value) }
            }
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey: settings.width,
                kCVPixelBufferHeightKey: settings.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &colorFramePool)
        }
        guard let colorConverter, let colorFramePool else { return nil }
        var converted: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, colorFramePool, &converted) == kCVReturnSuccess,
            let converted, VTPixelTransferSessionTransferImage(colorConverter, from: image, to: converted) == noErr
        else { return nil }
        return converted
    }

    private func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let rawStatus = attachments.first?[.status] as? Int
        else { return false }
        return SCFrameStatus(rawValue: rawStatus) == .complete
    }

    private func send(
        _ encoded: CMSampleBuffer, index: UInt64, captureNanoseconds: UInt64, encodeMicroseconds: UInt32,
        droppedFrameCount: UInt32
    ) {
        guard let block = CMSampleBufferGetDataBuffer(encoded) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(encoded, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(encoded), let sets = ParameterSets.encode(format) {
            link.send(.videoFormat, sets)
        }

        let header = FrameHeader(
            index: index, captureNanoseconds: captureNanoseconds, encodeMicroseconds: encodeMicroseconds,
            droppedFrameCount: droppedFrameCount, isKeyframe: isKeyframe)
        let byteCount = CMBlockBufferGetDataLength(block)
        var payload = header.encoded()
        payload.count = FrameHeader.byteCount + byteCount
        payload.withUnsafeMutableBytes { bytes in
            _ = CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: byteCount,
                destination: bytes.baseAddress!.advanced(by: FrameHeader.byteCount))
        }
        link.send(.videoFrame, payload)

        lock.lock()
        let now = hostClockNanoseconds()
        if lastSendNanoseconds != 0, now > lastSendNanoseconds {
            let instantBytesPerSecond = Double(byteCount) / (Double(now - lastSendNanoseconds) / 1e9)
            sentBytesPerSecond = sentBytesPerSecond * 0.95 + instantBytesPerSecond * 0.05
        }
        lastSendNanoseconds = now
        lock.unlock()
    }
}
