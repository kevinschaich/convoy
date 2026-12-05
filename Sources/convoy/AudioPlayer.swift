import AVFoundation

/// Plays the server's sound as it arrives. It keeps at most about a fifth of a second waiting, so
/// sound never drifts behind the picture; anything beyond that is skipped.
final class AudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private let lock = NSLock()
    private var waitingFrameCount = 0
    private var started = false
    private var warmUpPacketsLeft = 0
    /// Samples that have finished playing, for tests.
    private(set) var playedFrameCount = 0

    var isMuted = false {
        didSet { node.volume = isMuted ? 0 : 1 }
    }

    /// From the connection's queue.
    func play(_ payload: Data) {
        guard payload.count > 5, !isMuted else { return }
        let sampleRate = Double(payload.readBigEndian(at: 0) as UInt32)
        let channelCount = Int(payload[payload.startIndex + 4])
        guard sampleRate > 0, channelCount == 2 else { return }
        guard prepare(sampleRate: sampleRate), let format else { return }

        let frameCount = (payload.count - 5) / 4
        lock.lock()
        let waiting = waitingFrameCount
        lock.unlock()
        // The sound hardware takes a moment to start; whatever arrived meanwhile would sit in front of
        // everything after it as permanent delay, so the first fifth of a second is not queued.
        if warmUpPacketsLeft > 0 {
            warmUpPacketsLeft -= 1
            return
        }
        guard frameCount > 0, Double(waiting) < sampleRate * 0.1,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
            let channels = buffer.floatChannelData
        else { return }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        payload.withUnsafeBytes { bytes in
            let samples = bytes.baseAddress!.advanced(by: 5).assumingMemoryBound(to: Int16.self)
            for frame in 0..<frameCount {
                channels[0][frame] = Float(Int16(littleEndian: samples[frame * 2])) / 32768
                channels[1][frame] = Float(Int16(littleEndian: samples[frame * 2 + 1])) / 32768
            }
        }

        lock.lock()
        waitingFrameCount += frameCount
        lock.unlock()
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.waitingFrameCount -= frameCount
            self.playedFrameCount += frameCount
            self.lock.unlock()
        }
    }

    func stop() {
        guard started else { return }
        node.stop()
        engine.stop()
        started = false
        lock.lock()
        waitingFrameCount = 0
        lock.unlock()
    }

    private func prepare(sampleRate: Double) -> Bool {
        if started, format?.sampleRate == sampleRate { return true }
        stop()
        guard let wanted = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return false }
        if format == nil { engine.attach(node) }
        engine.disconnectNodeOutput(node)
        engine.connect(node, to: engine.mainMixerNode, format: wanted)
        format = wanted
        do {
            try engine.start()
        } catch {
            return false
        }
        node.volume = isMuted ? 0 : 1
        node.play()
        started = true
        warmUpPacketsLeft = 10
        return true
    }
}
