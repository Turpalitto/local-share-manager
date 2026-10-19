// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "LocalShareManager",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "LocalShareManager", targets: ["LocalShareManager"]),
        .executable(name: "LocalShareAgent", targets: ["LocalShareAgent"])
    ],
    targets: [
        .executableTarget(name: "LocalShareManager"),
        .executableTarget(name: "LocalShareAgent", path: "Sources/LocalShareAgent", sources: ["main.c"]),
        .testTarget(name: "LocalShareManagerTests", dependencies: ["LocalShareManager"])
    ],
    swiftLanguageModes: [.v5]
)
