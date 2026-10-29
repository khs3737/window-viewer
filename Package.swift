// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WindowViewer",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "WindowViewer")]
)
