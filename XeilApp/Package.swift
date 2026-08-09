// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "XeilApp",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "XeilApp",
            path: "Sources/XeilApp"
        )
    ]
)
