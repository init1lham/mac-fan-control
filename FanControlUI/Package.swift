// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "FanControlApp",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "FanControlApp", path: "Sources/FanControlApp")
    ]
)
