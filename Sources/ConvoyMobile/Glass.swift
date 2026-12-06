import UIKit

/// Liquid Glass on iOS 26 and later, the material it replaced before.
enum Glass {
    /// For a floating bar, card or message.
    static var surface: UIVisualEffect {
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect()
            glass.isInteractive = true
            return glass
        }
        return UIBlurEffect(style: .systemThickMaterialDark)
    }

    /// Shapes a glass surface: a capsule, or rounded corners of `radius`. Glass draws its own edge,
    /// which clipping the layer would cut off.
    static func shape(_ view: UIVisualEffectView, radius: CGFloat? = nil) {
        if #available(iOS 26.0, *) {
            if let radius {
                view.cornerConfiguration = .corners(radius: .fixed(radius))
            } else {
                view.cornerConfiguration = .capsule()
            }
            return
        }
        view.layer.cornerRadius = radius ?? 22
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
    }

    /// A button that stands on its own over the picture, such as the handle that brings the bar back.
    static func button() -> UIButton.Configuration {
        if #available(iOS 26.0, *) { return .glass() }
        return .gray()
    }
}
