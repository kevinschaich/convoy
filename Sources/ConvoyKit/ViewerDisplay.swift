import Foundation

/// A size for the server's display, in points, as offered in macOS's Displays settings.
struct DisplaySize: Equatable {
    var pointWidth: Int
    var pointHeight: Int
    /// False for the one-pixel-per-point entry, the display's native resolution.
    var retina: Bool

    var key: String { "\(pointWidth)x\(pointHeight)\(retina ? "" : "@1x")" }

    /// A size from its key, for one the display itself does not list (chosen on the server).
    init?(key: String) {
        let retina = !key.hasSuffix("@1x")
        let parts = key.replacingOccurrences(of: "@1x", with: "").split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        self.init(pointWidth: parts[0], pointHeight: parts[1], retina: retina)
    }

    init(pointWidth: Int, pointHeight: Int, retina: Bool) {
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.retina = retina
    }
}

/// The screen a picture is made for: a display of a Mac, or an iPhone's or iPad's screen. The server
/// makes a display with its pixels, its refresh rate and the same desktop sizes to choose from.
struct ViewerDisplay {
    var name: String
    var pixelWidth: Int
    var pixelHeight: Int
    var refreshHertz: Int
    /// Largest first.
    var sizes: [DisplaySize]
    var defaultSize: DisplaySize
    /// The size used when none was chosen: on a Mac the size the display is in now.
    var currentSize: DisplaySize

    /// The size chosen for this display: one from its own list, or one picked on the server that the
    /// list does not have, or else its current size.
    func chosenSize(in settings: ViewerSettings) -> DisplaySize {
        guard let key = settings.sizeKeys[name] else { return currentSize }
        return sizes.first { $0.key == key } ?? DisplaySize(key: key) ?? currentSize
    }

    /// The sizes to offer, with the chosen one first if the list lacks it.
    func offeredSizes(in settings: ViewerSettings) -> [DisplaySize] {
        let chosen = chosenSize(in: settings)
        return sizes.contains(chosen) ? sizes : [chosen] + sizes
    }

    func label(for size: DisplaySize) -> String {
        "\(size.pointWidth) × \(size.pointHeight)\(size == defaultSize ? "  (Default)" : "")"
    }

    /// What to ask the server for. `app` is set for a window showing one app, with the size wanted for
    /// its window in pixels of the picture.
    func request(with settings: ViewerSettings, app: (bundleID: String, pixels: (width: Int, height: Int)?)? = nil) -> StreamRequest {
        let size = chosenSize(in: settings)
        return StreamRequest(
            mode: .display, pixelWidth: pixelWidth, pixelHeight: pixelHeight, framesPerSecond: refreshHertz,
            audio: settings.playsSound, pointWidth: size.pointWidth, pointHeight: size.pointHeight, quality: settings.quality,
            displaySizes: sizes.filter(\.retina).map { [$0.pointWidth, $0.pointHeight] }, retina: size.retina,
            appBundleID: app?.bundleID, appPixelWidth: app?.pixels?.width, appPixelHeight: app?.pixels?.height)
    }
}

/// Where a picture of `video` pixels sits in `bounds` when shown whole, keeping its shape, centred.
func fittedPictureRect(for video: CGSize, in bounds: CGRect) -> CGRect {
    guard video.width > 0, video.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
    let scale = min(bounds.width / video.width, bounds.height / video.height)
    let size = CGSize(width: video.width * scale, height: video.height * scale)
    return CGRect(
        x: bounds.minX + (bounds.width - size.width) / 2, y: bounds.minY + (bounds.height - size.height) / 2,
        width: size.width, height: size.height)
}

/// A point in a view as a place on the picture shown in `picture`, 0–1 from its top-left, as the
/// server takes mouse positions.
func picturePlace(of point: CGPoint, in picture: CGRect) -> (x: Double, y: Double) {
    (Double((point.x - picture.minX) / max(picture.width, 1)), Double((point.y - picture.minY) / max(picture.height, 1)))
}

extension InputEvent {
    /// A mouse event at a point in a view where the picture is shown in `picture`.
    static func pointer(
        _ kind: Kind, at point: CGPoint, in picture: CGRect, button: Int = 0, clickCount: Int = 1, flags: UInt64 = 0
    ) -> InputEvent {
        var input = InputEvent(kind: kind)
        (input.x, input.y) = picturePlace(of: point, in: picture)
        input.button = button
        input.clickCount = clickCount
        input.flags = flags
        return input
    }
}
