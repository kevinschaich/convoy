// Draws Convoy's app icon: the Mac's into an iconset for Resources/AppIcon.icns, and the iPhone and
// iPad's into their asset catalog. Run with scripts/make-icon.sh.
import AppKit

/// A dark tile carrying the two screens macOS uses for Screen Mirroring. On a Mac the icon draws its
/// own rounded tile and shadow; on an iPhone or iPad the tile fills the square, opaque, and the
/// system rounds it.
func drawIcon(pixels: Int, fillsSquare: Bool = false) -> NSBitmapImageRep {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let context = NSGraphicsContext.current!.cgContext
    // Everything below is laid out on macOS's 1024-point icon grid, whose tile is 824 points; for a
    // square-filling icon the tile is scaled up to the whole square.
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    if fillsSquare {
        context.translateBy(x: 512, y: 512)
        context.scaleBy(x: 1024 / 824, y: 1024 / 824)
        context.translateBy(x: -512, y: -512)
    }

    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = fillsSquare
        ? CGPath(rect: tile, transform: nil) : CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    if !fillsSquare { context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.35)) }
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
let mobileOutput = URL(fileURLWithPath: CommandLine.arguments[2])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: mobileOutput, withIntermediateDirectories: true)
// The App Store takes an iPhone and iPad icon only without an alpha channel.
let square = drawIcon(pixels: 1024, fillsSquare: true).cgImage!
let opaque = CGContext(
    data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
opaque.draw(square, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
try NSBitmapImageRep(cgImage: opaque.makeImage()!).representation(using: .png, properties: [:])!
    .write(to: mobileOutput.appendingPathComponent("AppIcon.png"))
try Data("""
    {
      "images" : [{ "filename" : "AppIcon.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }],
      "info" : { "author" : "xcode", "version" : 1 }
    }
    """.utf8).write(to: mobileOutput.appendingPathComponent("Contents.json"))
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    let data = drawIcon(pixels: points * scale).representation(using: .png, properties: [:])!
    try data.write(to: output.appendingPathComponent(name))
}
