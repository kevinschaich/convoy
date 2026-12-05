// Draws Convoy's app icon and writes Resources/AppIcon.icns. Run with scripts/make-icon.sh.
import AppKit

/// A dark tile carrying the two screens macOS uses for Screen Mirroring.
func drawIcon(pixels: Int) -> NSBitmapImageRep {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let context = NSGraphicsContext.current!.cgContext
    // Everything below is laid out on macOS's 1024-point icon grid.
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)

    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.35))
    context.addPath(tilePath)
    context.setFillColor(CGColor(gray: 0.04, alpha: 1))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(tilePath)
    context.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let background = CGGradient(
        colorsSpace: space,
        colors: [CGColor(srgbRed: 0.13, green: 0.13, blue: 0.15, alpha: 1), CGColor(srgbRed: 0.03, green: 0.03, blue: 0.04, alpha: 1)] as CFArray,
        locations: [0, 1])!
    context.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    context.restoreGState()

    // The symbol macOS itself uses for Screen Mirroring, in white.
    let configuration = NSImage.SymbolConfiguration(pointSize: 400, weight: .medium)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration)
    {
        let width: CGFloat = 520
        let height = width * symbol.size.height / symbol.size.width
        symbol.draw(in: CGRect(x: 512 - width / 2, y: 512 - height / 2, width: width, height: height))
    }

    NSGraphicsContext.restoreGraphicsState()
    return bitmap
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    let data = drawIcon(pixels: points * scale).representation(using: .png, properties: [:])!
    try data.write(to: output.appendingPathComponent(name))
}
