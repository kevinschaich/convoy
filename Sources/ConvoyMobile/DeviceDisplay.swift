import UIKit

/// This iPhone's or iPad's screen as the server should make its display for it: the screen's own
/// pixels and refresh rate, and a few desktop sizes from larger text to more space.
extension ViewerDisplay {
    /// Made for a picture filling `bounds` of `screen`. An iPhone always asks for a wide display: a Mac
    /// desktop the shape of a phone held upright has no room for its windows.
    init(screen: UIScreen, bounds: CGRect) {
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        var width = bounds.width * screen.nativeScale
        var height = bounds.height * screen.nativeScale
        if isPhone, height > width { swap(&width, &height) }
        let pixelWidth = ViewerDisplay.even(width)
        let pixelHeight = ViewerDisplay.even(height)

        // Two pixels a point matches an iPad's own text size. A phone's screen is small enough that a
        // Mac's text has to be a little smaller than its own for a desktop to fit on it.
        let standard = Double(pixelWidth) / (isPhone ? 1.75 : 2)
        let aspect = Double(pixelHeight) / Double(pixelWidth)
        let sizes = [1.6, 1.3, 1.0, 0.8].map { factor in
            let pointWidth = ViewerDisplay.even(standard * factor)
            return DisplaySize(pointWidth: pointWidth, pointHeight: ViewerDisplay.even(Double(pointWidth) * aspect), retina: true)
        }
        self.init(
            name: isPhone ? "iPhone" : "iPad", pixelWidth: pixelWidth, pixelHeight: pixelHeight,
            refreshHertz: max(screen.maximumFramesPerSecond, 60), sizes: sizes, defaultSize: sizes[2], currentSize: sizes[2])
    }

    private static func even(_ value: Double) -> Int {
        Int(value.rounded()) & ~1
    }
}
