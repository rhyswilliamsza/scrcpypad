// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScrcpyKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "ScrcpyKit", targets: ["ADBKit", "ScrcpyProtocol", "ScrcpySession", "MediaKit"]),
        .executable(name: "adbprobe", targets: ["adbprobe"]),
    ],
    targets: [
        // Refer to Sources/CSpake2/README.md.
        .target(name: "CSpake2", exclude: ["README.md", "LICENSE.boringssl", "LICENSE.fiat"]),
        .target(name: "ADBKit", dependencies: ["CSpake2"]),
        .target(name: "ScrcpyProtocol"),
        .target(
            name: "ScrcpySession", dependencies: ["ADBKit", "ScrcpyProtocol"],
            resources: [.copy("Resources/scrcpy-server-v5.2"), .copy("Resources/LICENSE.scrcpy.txt")]),
        .target(name: "MediaKit", dependencies: ["ScrcpyProtocol"]),
        .executableTarget(name: "adbprobe", dependencies: ["ADBKit", "ScrcpySession"]),
        .target(name: "TestSupport", dependencies: ["ADBKit"], path: "Tests/TestSupport"),
        .testTarget(name: "ADBKitTests", dependencies: ["ADBKit", "CSpake2", "TestSupport"]),
        .testTarget(name: "MediaKitTests", dependencies: ["MediaKit"]),
        .testTarget(name: "ScrcpyTests", dependencies: ["ScrcpyProtocol", "ScrcpySession", "TestSupport"]),
    ]
)
