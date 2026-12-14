// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "sightd",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "sightd", path: "Sources/sightd",
                          swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
