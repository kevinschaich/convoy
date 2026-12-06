import AVFoundation
import CoreMedia
import QuartzCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Puts one decoded picture on a renderer straight away.
enum FramePresenter {
    static func show(_ image: CVImageBuffer, on renderer: AVSampleBufferVideoRenderer, format: inout CMFormatDescription?) {
        if format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) ?? true {
            var created: CMFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &created)
            format = created
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample
        else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
            CFArrayGetCount(attachments) > 0
        {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
    }
}

/// Shows exactly one picture per screen refresh. Frames cross a network in clumps: shown the instant
/// they arrive, two that land inside one refresh overwrite each other and the next refresh has nothing
/// new, which looks choppy although nothing was lost. Waiting pictures are handed out one per refresh;
/// if more than two are waiting, the oldest are skipped so delay cannot build up.
final class FramePacer: NSObject {
    private let show: (CVImageBuffer) -> Void
    private let lock = NSLock()
    private var waiting: [CVImageBuffer] = []
    private var link: CADisplayLink?
    private var shownCount = 0
    private var skippedCount = 0

    /// `show` puts one picture on screen; it is called on the main thread.
    init(show: @escaping (CVImageBuffer) -> Void) {
        self.show = show
    }

    /// Call once the view is in a window, on the main thread. On a Mac the refreshes follow the
    /// display the view is on.
    func start(in view: PlatformView) {
        guard link == nil else { return }
        #if os(macOS)
        let link = view.displayLink(target: self, selector: #selector(refresh))
        #else
        let link = CADisplayLink(target: self, selector: #selector(refresh))
        #endif
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        lock.lock()
        waiting.removeAll()
        lock.unlock()
    }

    /// From the decoder's thread.
    func push(_ image: CVImageBuffer) {
        lock.lock()
        waiting.append(image)
        // Never hold more than three pictures: if the main thread pauses, held pictures starve the
        // decoder of buffers and the whole stream backs up behind it.
        while waiting.count > 3 {
            waiting.removeFirst()
            skippedCount += 1
        }
        lock.unlock()
    }

    /// Pictures shown and skipped since the last call.
    func takeCounts() -> (shown: Int, skipped: Int) {
        lock.lock()
        defer {
            shownCount = 0
            skippedCount = 0
            lock.unlock()
        }
        return (shownCount, skippedCount)
    }

    @objc private func refresh() {
        lock.lock()
        while waiting.count > 2 {
            waiting.removeFirst()
            skippedCount += 1
        }
        let image = waiting.isEmpty ? nil : waiting.removeFirst()
        if image != nil { shownCount += 1 }
        lock.unlock()
        if let image { show(image) }
    }
}
