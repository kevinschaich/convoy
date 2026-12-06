import Foundation

/// An app on a server that a viewer shows on its own: in a Mac's Dock, or in an iPhone's or iPad's list.
struct PinnedApp: Codable, Equatable {
    var bundleID: String
    var name: String
}

/// What a viewer last chose for a server. The server keeps no settings of its own.
struct ViewerSettings {
    /// The chosen size for each display, by name, as "WIDTHxHEIGHT" in points. A display with no
    /// choice uses its default size.
    var sizeKeys: [String: String] = [:]
    var quality = StreamQuality.lossless
    var playsSound = true

    static func load(for serverID: String) -> ViewerSettings {
        let defaults = UserDefaults.standard
        return ViewerSettings(
            sizeKeys: defaults.dictionary(forKey: "sizes.\(serverID)") as? [String: String] ?? [:],
            quality: defaults.string(forKey: "quality.\(serverID)").flatMap(StreamQuality.init(rawValue:)) ?? .lossless,
            playsSound: defaults.object(forKey: "sound.\(serverID)") as? Bool ?? true)
    }

    func save(for serverID: String) {
        let defaults = UserDefaults.standard
        defaults.set(sizeKeys, forKey: "sizes.\(serverID)")
        defaults.set(quality.rawValue, forKey: "quality.\(serverID)")
        defaults.set(playsSound, forKey: "sound.\(serverID)")
    }

    /// What the connection to a server carried when it was last measured, in megabits a second,
    /// kept separately for wired and Wi-Fi.
    static func linkSpeed(for serverID: String, path: String) -> Double? {
        let value = UserDefaults.standard.double(forKey: "linkSpeed.\(serverID).\(path)")
        return value > 0 ? value : nil
    }

    /// Whether the stream info panel is shown, one choice for every viewer.
    static var showsStreamInfo: Bool {
        get { UserDefaults.standard.bool(forKey: "showsStreamInfo") }
        set { UserDefaults.standard.set(newValue, forKey: "showsStreamInfo") }
    }

    static func saveLinkSpeed(_ megabitsPerSecond: Double, for serverID: String, path: String) {
        UserDefaults.standard.set(megabitsPerSecond, forKey: "linkSpeed.\(serverID).\(path)")
    }

    /// Whether a quality aims higher than the connection was measured to carry.
    static func exceedsLink(_ quality: StreamQuality, megabitsPerSecond ceiling: Double?) -> Bool {
        guard let target = quality.targetMegabitsPerSecond, let ceiling else { return false }
        return Double(target) > ceiling
    }

    /// A quality's description in a menu: its target, or for lossless what the connection carries.
    static func detail(for quality: StreamQuality, megabitsPerSecond ceiling: Double?) -> String {
        quality.targetMegabitsPerSecond.map { "\($0) Mbit/s" }
            ?? (ceiling.map { String(format: "up to %.0f Mbit/s", $0) } ?? "every pixel exact")
    }
}

/// The readings the stream info panel shows, and the one line of them under a window's title.
struct StreamReadings {
    var pixelWidth = 0
    var pixelHeight = 0
    /// The rate pictures are arriving at now, which falls when the server's screen is still.
    var framesPerSecond = 0.0
    var megabitsPerSecond = 0.0
    var bitsPerColor = 0
    var highDynamicRange = false
    /// Frames skipped or lost since the stream began.
    var droppedFrames = 0
    /// "wired", "Wi-Fi" or empty.
    var pathName = ""

    /// Each reading's name and value, in the order the panel shows them.
    var items: [(name: String, value: String)] {
        [
            ("Resolution", pixelWidth > 0 ? "\(pixelWidth) × \(pixelHeight)" : "—"),
            ("Frame Rate", String(format: "%.0f fps", framesPerSecond)),
            ("Bitrate", StreamReadings.bitrateText(megabitsPerSecond)),
            ("Color", bitsPerColor > 0 ? "\(bitsPerColor)-bit" : "—"),
            ("HDR", highDynamicRange ? "On" : "Off"),
            ("Dropped", "\(droppedFrames)"),
        ]
    }

    /// Where HDR is in `items`, as it is drawn dimmer when off.
    static let dynamicRangeIndex = 4

    /// Which readings go first when there is not room for all: colour depth, HDR, dropped frames,
    /// bitrate, then frame rate. Resolution always stays.
    static let dropOrder = [3, 4, 5, 2, 1]

    var summary: String {
        String(
            format: "%d×%d · %.0f fps · %.0f Mbit/s · %d dropped", pixelWidth, pixelHeight, framesPerSecond,
            megabitsPerSecond, droppedFrames)
            + (pathName.isEmpty ? "" : " · \(pathName)")
    }

    static func bitrateText(_ megabitsPerSecond: Double) -> String {
        if megabitsPerSecond >= 1000 { return String(format: "%.2f Gbit/s", megabitsPerSecond / 1000) }
        if megabitsPerSecond >= 10 { return String(format: "%.0f Mbit/s", megabitsPerSecond) }
        return String(format: "%.1f Mbit/s", megabitsPerSecond)
    }
}
