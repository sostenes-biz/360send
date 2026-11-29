// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Go360",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Go360", path: "Sources/Go360")
    ]
)
