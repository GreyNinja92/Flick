// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Flick",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "RemoteCore"),
        .executableTarget(name: "Flick", dependencies: ["RemoteCore"]),
        .testTarget(name: "RemoteCoreTests", dependencies: ["RemoteCore"], exclude: ["fake_apple_tv.py"]),
        .testTarget(name: "AppTests", dependencies: ["Flick", "RemoteCore"]),
    ]
)
