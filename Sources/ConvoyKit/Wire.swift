import CoreMedia
import Foundation

/// The first port the server tries; it takes the next free one of `portCount` if this is busy.
enum ServicePort {
    static let first: UInt16 = 48210
    static let count: UInt16 = 5
    static let bonjourType = "_convoy._tcp"
}

/// Every message on the connection is one byte of kind, four bytes of big-endian payload length, then the payload.
enum MessageKind: UInt8 {
    case hello = 1
    case stream = 2
    case videoFormat = 3
    case videoFrame = 4
    case configure = 5
    case input = 6
    case clipboard = 7
    case ping = 8
    case pong = 9
    case keyframeRequest = 10
    case notice = 11
    /// Sound: four bytes of sample rate, one of channel count, then interleaved 16-bit samples.
    case audio = 12
    /// Viewer to server: send as much as the connection will carry for this many milliseconds.
    /// Server to viewer: the test is over.
    case speedTest = 13
    /// Filler sent during a speed test.
    case speedData = 14
    /// Server to viewer: someone changed the display's size in the server's own Displays settings.
    case displayChanged = 15
    /// Server to the controlling viewer: the app now in front on the server.
    case frontApp = 16
    /// A one-app viewer to the server: its window came to the front, so bring its app to the front.
    case activate = 17
    /// Viewer to server: a piece of a file dropped on the picture. See `FileChunk`.
    case fileChunk = 18
    /// Viewer to server: files are being held over the picture. See `FileHover`.
    case fileHover = 19
    /// Server to viewer: files are being dragged on the server, and can be dragged out of the picture.
    case dragOffer = 20
    /// Viewer to server: send one of the files it offered. See `FileRequest`.
    case fileRequest = 21
    /// Server to viewer: a piece of a requested file, in the same form as `fileChunk`.
    case fileData = 22
    /// Server to the controlling viewer: whether the screen is locked. See `LockState`.
    case lockState = 23
    /// Viewer to server: the login password, as UTF-8, to type at the lock screen. Typed only if the
    /// screen is locked, and only once each time it locks.
    case unlock = 24
}

/// What a server says the moment a viewer connects.
struct Hello: Codable {
    var id: String
    var name: String
    /// The account the server runs as, which a viewer can reach it as over SSH.
    var account: String?
}

/// What a stream is for.
enum StreamMode: String, Codable {
    /// A viewer window: the picture is made for one of the viewer's displays and the viewer controls
    /// the server.
    case display
    /// A small, slow picture for the menu's tiles. Never changes the server's displays or takes control.
    case preview
    /// An AI agent working through Convoy: sees the server's main display as it is, at a modest size
    /// and rate, and may use its mouse and keyboard, beside any viewer rather than taking over from it.
    case agent
}

/// How much the picture may be compressed. Lossless reproduces every pixel and uses whatever that
/// takes; the others aim for a bitrate. The top three keep colour at full resolution with 10-bit
/// precision; Low and Extra Low use ordinary video colour, which goes further on few bits.
enum StreamQuality: String, Codable, CaseIterable {
    case lossless, extraHigh, high, medium, low, extraLow

    var label: String {
        switch self {
        case .lossless: return "Lossless"
        case .extraHigh: return "Extra High"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .extraLow: return "Extra Low"
        }
    }

    /// The bitrate to aim for, or nil for lossless.
    var targetMegabitsPerSecond: Int? {
        switch self {
        case .lossless: return nil
        case .extraHigh: return 1000
        case .high: return 500
        case .medium: return 250
        case .low: return 50
        case .extraLow: return 10
        }
    }

    var keepsFullColor: Bool {
        self == .lossless || self == .extraHigh || self == .high || self == .medium
    }
}

/// An app on the server, as the viewer needs it to offer a shortcut: what to call it, how to find
/// it again, and its icon as a PNG.
struct RemoteApp: Codable {
    var bundleID: String
    var name: String
    var iconPNG: Data?
}

/// Files held over the picture during a drag, before they are dropped. The server holds a drag of
/// its own over the same place, so the app there shows where the files would land.
struct FileHover: Codable {
    enum Phase: String, Codable {
        /// The files came over the picture; `names` says what they are.
        case entered
        case moved
        /// The files left without being dropped.
        case left
    }

    /// The same for the whole drag, and for the pieces of the files if they are dropped.
    var dropID: String
    var phase: Phase
    var names: [String]?
    /// Where on the picture, 0–1 from its top-left.
    var x: Double
    var y: Double
}

/// A file being dragged on the server that the viewer may take.
struct RemoteFile: Codable {
    /// Names the file for this drag only; the server sends nothing it did not offer.
    var id: String
    var name: String
}

struct FileRequest: Codable {
    /// Chosen by the viewer; comes back as each piece's `dropID`.
    var transferID: String
    var fileID: String
}

/// A piece of a file the viewer was given by drag and drop, sent a megabyte at a time so the mouse
/// and keyboard are never stuck behind a large file. On the wire: four bytes giving the length of
/// this description as JSON, the description, then the file's bytes.
struct FileChunk: Codable {
    /// The same for every file dropped together.
    var dropID: String
    var name: String
    var fileIndex: Int
    var fileCount: Int
    /// True on a file's last piece.
    var endsFile: Bool
    /// True when the file could not be read; nothing more follows.
    var failed: Bool?
    /// Where on the picture the files were dropped, 0–1 from its top-left.
    var x: Double
    var y: Double

    func encoded(with bytes: Data) -> Data {
        let description = encodeJSON(self)
        var message = Data(capacity: description.count + bytes.count + 4)
        message.appendBigEndian(UInt32(description.count))
        message.append(description)
        message.append(bytes)
        return message
    }

    static func decode(_ message: Data) -> (chunk: FileChunk, bytes: Data)? {
        guard message.count >= 4 else { return nil }
        let length = Int(message.readBigEndian(at: 0) as UInt32)
        guard message.count >= 4 + length,
            let chunk = decodeJSON(FileChunk.self, message.subdata(in: (message.startIndex + 4)..<(message.startIndex + 4 + length)))
        else { return nil }
        return (chunk, message.subdata(in: (message.startIndex + 4 + length)..<message.endIndex))
    }
}

/// The size a server's display was switched to from its own Displays settings.
struct DisplayChange: Codable {
    var pointWidth: Int
    var pointHeight: Int
    var retina: Bool
}

/// What the viewer asks for. The server applies it and answers with a `StreamDescription`.
struct StreamRequest: Codable, Equatable {
    var mode: StreamMode
    /// For `display`: the native pixels of the viewer's display, which is what is streamed.
    /// For `preview`: the size of the tile in pixels.
    var pixelWidth: Int
    var pixelHeight: Int
    var framesPerSecond: Int
    /// True to receive the server's sound as well.
    var audio: Bool?
    /// The desktop size in points the viewer wants, the "looks like" size macOS shows in Displays
    /// settings. A Retina size is drawn at twice this many pixels and resampled to the display's own
    /// pixels, which is how macOS itself does Larger Text and More Space.
    var pointWidth: Int?
    var pointHeight: Int?
    /// Lossless when absent.
    var quality: StreamQuality?
    /// The sizes, in points, that the viewer's display offers in its own Displays settings. The server
    /// offers the same ones on its display, so its settings match the viewer's choice.
    var displaySizes: [[Int]]?
    /// False when the wanted size is one pixel per point (the display's native resolution).
    var retina: Bool?
    /// Set to show one app only: the server opens it and streams just its windows. Such a viewer
    /// works beside the one that controls the whole screen instead of taking over from it.
    var appBundleID: String?
    /// With `appBundleID`: the size the viewer would like the app's window to be, in pixels of the
    /// picture. Absent, the window stays the size it is.
    var appPixelWidth: Int?
    var appPixelHeight: Int?
}

/// What the server is sending after applying a request.
struct StreamDescription: Codable {
    var mode: StreamMode
    var pixelWidth: Int
    var pixelHeight: Int
    var framesPerSecond: Int
    var displayRefreshHertz: Double
    var usesVirtualDisplay: Bool
    /// True when the picture carries highlights brighter than white.
    var highDynamicRange: Bool
    /// Bits for each colour of a pixel: 10 for the tiers that keep full colour, otherwise 8.
    var bitsPerColor: Int
}

struct LockState: Codable {
    var locked: Bool
}

struct Notice: Codable {
    var message: String
    /// True when another viewer took control: this viewer must not reconnect by itself, or the two
    /// would take the server from each other forever.
    var takenOver: Bool?
}

struct InputEvent: Codable {
    enum Kind: String, Codable {
        case mouseMove, mouseDown, mouseUp, scroll, keyDown, keyUp, flagsChanged
        /// `text` typed key by key.
        case text
    }

    var kind: Kind
    /// 0–1 across the picture from the top-left.
    var x: Double = 0
    var y: Double = 0
    var button: Int = 0
    var clickCount: Int = 1
    var deltaX: Double = 0
    var deltaY: Double = 0
    var keyCode: Int = 0
    var flags: UInt64 = 0
    var text: String?
}

struct FrameHeader {
    static let byteCount = 25

    var index: UInt64
    var captureNanoseconds: UInt64
    var encodeMicroseconds: UInt32
    /// Frames the server has skipped so far because the network could not keep up.
    var droppedFrameCount: UInt32
    var isKeyframe: Bool

    func encoded() -> Data {
        var data = Data(capacity: FrameHeader.byteCount)
        data.appendBigEndian(index)
        data.appendBigEndian(captureNanoseconds)
        data.appendBigEndian(encodeMicroseconds)
        data.appendBigEndian(droppedFrameCount)
        data.append(isKeyframe ? 1 : 0)
        return data
    }

    init(
        index: UInt64, captureNanoseconds: UInt64, encodeMicroseconds: UInt32, droppedFrameCount: UInt32,
        isKeyframe: Bool
    ) {
        self.index = index
        self.captureNanoseconds = captureNanoseconds
        self.encodeMicroseconds = encodeMicroseconds
        self.droppedFrameCount = droppedFrameCount
        self.isKeyframe = isKeyframe
    }

    init?(_ data: Data) {
        guard data.count >= FrameHeader.byteCount else { return nil }
        index = data.readBigEndian(at: 0)
        captureNanoseconds = data.readBigEndian(at: 8)
        encodeMicroseconds = data.readBigEndian(at: 16)
        droppedFrameCount = data.readBigEndian(at: 20)
        isKeyframe = data[data.startIndex + 24] == 1
    }
}

extension Data {
    mutating func appendBigEndian<Integer: FixedWidthInteger>(_ value: Integer) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func readBigEndian<Integer: FixedWidthInteger>(at offset: Int) -> Integer {
        var value: Integer = 0
        let size = MemoryLayout<Integer>.size
        Swift.withUnsafeMutableBytes(of: &value) { destination in
            _ = copyBytes(to: destination, from: (startIndex + offset)..<(startIndex + offset + size))
        }
        return Integer(bigEndian: value)
    }
}

func encodeJSON<Value: Encodable>(_ value: Value) -> Data {
    (try? JSONEncoder().encode(value)) ?? Data()
}

func decodeJSON<Value: Decodable>(_ type: Value.Type, _ data: Data) -> Value? {
    try? JSONDecoder().decode(type, from: data)
}

func hostClockNanoseconds() -> UInt64 {
    let seconds = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
    return UInt64(seconds * 1_000_000_000)
}

/// The HEVC parameter sets (VPS, SPS, PPS) a decoder needs before the first keyframe.
enum ParameterSets {
    static func encode(_ format: CMFormatDescription) -> Data? {
        var count = 0
        var status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        guard status == noErr, count > 0, count < 256 else { return nil }

        var data = Data([UInt8(count)])
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let pointer else { return nil }
            data.appendBigEndian(UInt32(size))
            data.append(pointer, count: size)
        }
        return data
    }

    static func decode(_ data: Data) -> CMFormatDescription? {
        guard let count = data.first.map(Int.init), count > 0 else { return nil }
        var sets: [Data] = []
        var offset = 1
        for _ in 0..<count {
            guard data.count >= offset + 4 else { return nil }
            let size = Int(data.readBigEndian(at: offset) as UInt32)
            offset += 4
            guard data.count >= offset + size else { return nil }
            sets.append(data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + size)))
            offset += size
        }

        let buffers = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: buffer, count: set.count)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }

        var format: CMFormatDescription?
        let pointers = buffers.map { UnsafePointer($0) }
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: count, parameterSetPointers: pointers,
            parameterSetSizes: sets.map(\.count), nalUnitHeaderLength: 4, extensions: nil,
            formatDescriptionOut: &format)
        return status == noErr ? format : nil
    }
}
