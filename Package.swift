// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "weightroom",
    platforms: [.macOS(.v13)],
    targets: [
        // Everything except the user interface: sampling, rules, settings, Claude, the local server.
        .target(name: "WeightRoomCore"),
        // One program with three faces: command line, menu bar item and window.
        .executableTarget(name: "weightroom", dependencies: ["WeightRoomCore"]),
        .testTarget(name: "WeightRoomCoreTests", dependencies: ["WeightRoomCore"], resources: [.copy("golden.json")]),
    ]
)
