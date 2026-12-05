import CoreMedia
import Foundation
import VideoToolbox

struct EncoderSettings {
    var width: Int
    var height: Int
    var framesPerSecond: Int
    /// 0–1. The encoder spends whatever bitrate this quality needs; there is no bitrate target or cap.
    var quality: Double
    /// Only the benchmark sets these, to compare against quality mode.
    var bitsPerSecond: Int?
    var lowLatencyRateControl = false
    /// True to keep colour at full resolution (4:4:4). Video normally halves it (4:2:0), which smears
    /// the coloured edges of small text.
    var fullColorResolution = false
    /// True when the frames are in Display P3, the colour space of the screen they came from.
    var wideColor = false
    /// True when the frames are high dynamic range: Display P3 with the PQ tone curve, where values
    /// brighter than ordinary white are kept.
    var highDynamicRange = false
    /// Whether the captured pixels are Display P3 rather than sRGB. Capture and the stream's colour
    /// tags both follow this, so the viewer is never told a colour space the pixels are not in.
    var capturesDisplayP3: Bool { highDynamicRange || (fullColorResolution && wideColor) }
}

enum EncoderError: Error, CustomStringConvertible {
    case createFailed(OSStatus)

    var description: String {
        switch self {
        case .createFailed(let status): return "the hardware HEVC encoder could not be created (status \(status))"
        }
    }
}

/// A hardware HEVC session with no frame reordering, so every frame can be decoded as it arrives.
/// It never uses VideoToolbox's low-latency rate control, which cuts throughput to well under 120 frames a second.
func makeEncoderSession(_ settings: EncoderSettings) throws -> VTCompressionSession {
    var specification: [CFString: Any] = [
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
    ]
    if settings.lowLatencyRateControl {
        specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
    }

    var created: VTCompressionSession?
    let status = VTCompressionSessionCreate(
        allocator: kCFAllocatorDefault, width: Int32(settings.width), height: Int32(settings.height),
        codecType: kCMVideoCodecType_HEVC, encoderSpecification: specification as CFDictionary,
        imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
        compressionSessionOut: &created)
    guard status == noErr, let session = created else { throw EncoderError.createFailed(status) }

    var properties: [CFString: Any] = [
        kVTCompressionPropertyKey_RealTime: true,
        kVTCompressionPropertyKey_AllowFrameReordering: false,
        kVTCompressionPropertyKey_ExpectedFrameRate: settings.framesPerSecond,
        kVTCompressionPropertyKey_MaxKeyFrameInterval: 1_000_000,
        kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
        kVTCompressionPropertyKey_ColorPrimaries: settings.capturesDisplayP3
            ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2,
        // Full-colour frames are converted from the screen's own sRGB pixels and keep its tone curve,
        // so nothing along the way re-maps brightness levels.
        kVTCompressionPropertyKey_TransferFunction: settings.highDynamicRange
            ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
            : settings.fullColorResolution ? kCVImageBufferTransferFunction_sRGB : kCVImageBufferTransferFunction_ITU_R_709_2,
        kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ]
    // There is no named profile for 4:4:4; left unset, the encoder picks the range-extensions profile
    // that matches the frames it is given.
    if !settings.fullColorResolution {
        properties[kVTCompressionPropertyKey_ProfileLevel] = kVTProfileLevel_HEVC_Main_AutoLevel
    }
    if let bitsPerSecond = settings.bitsPerSecond {
        properties[kVTCompressionPropertyKey_AverageBitRate] = bitsPerSecond
    } else {
        properties[kVTCompressionPropertyKey_Quality] = settings.quality
    }
    // Real-time first: the maximum real-time rate may only be set once the session is in real-time mode.
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    if #available(macOS 15.0, *) {
        // Tells the encoder frames can really arrive this fast, so it configures itself to keep up.
        let result = VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_MaximumRealTimeFrameRate,
            value: settings.framesPerSecond as CFNumber)
        if result != noErr {
            FileHandle.standardError.write(Data("encoder refused the maximum real-time rate (status \(result))\n".utf8))
        }
    }
    for (key, value) in properties {
        let result = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        if result != noErr, key == kVTCompressionPropertyKey_Quality {
            FileHandle.standardError.write(Data("encoder refused the quality setting (status \(result))\n".utf8))
        }
    }
    VTCompressionSessionPrepareToEncodeFrames(session)
    return session
}
