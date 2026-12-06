// swift-tools-version:6.0
import PackageDescription

// The Mac app is built from its own folder plus ConvoyKit, the code it shares with the iPhone and iPad
// app. Both are compiled as one module, so the shared code needs no public declarations. The iPhone and
// iPad app is built from ConvoyKit and ConvoyMobile by the project in ios/.
let package = Package(
    name: "convoy",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        .executableTarget(
            name: "convoy",
            dependencies: ["CVirtualDisplay"],
            path: "Sources",
            exclude: ["CVirtualDisplay", "ConvoyMobile"],
            sources: ["convoy", "ConvoyKit"],
            swiftSettings: [.unsafeFlags(["-O"])]
        ),
    ],
    swiftLanguageModes: [.v5]
)
