// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "convoy",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        .executableTarget(
            name: "convoy",
            dependencies: ["CVirtualDisplay"],
            path: "Sources/convoy",
            swiftSettings: [.unsafeFlags(["-O"])]
        ),
    ],
    swiftLanguageModes: [.v5]
)
