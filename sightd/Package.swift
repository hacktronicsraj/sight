// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "sightd",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(name: "sightd", path: "Sources/sightd",
                          swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
