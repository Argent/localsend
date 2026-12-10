// swift-tools-version: 6.2
import Foundation
import PackageDescription

// The static library is built by build.sh: cargo build --release -p localsend-bridge
let libraries = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../target/release").standardized.path

let settings: [SwiftSetting] = [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "LocalSend",
    platforms: [.macOS(.v26)],
    targets: [
        .target(
            name: "CBridge",
            linkerSettings: [
                .unsafeFlags(["-L\(libraries)"]),
                .linkedLibrary("localsend_bridge"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
            ]),
        .target(name: "LocalSendCore", dependencies: ["CBridge"], swiftSettings: settings),
        .executableTarget(name: "LocalSend", dependencies: ["LocalSendCore"], swiftSettings: settings),
        .testTarget(name: "LocalSendCoreTests", dependencies: ["LocalSendCore"], swiftSettings: settings),
    ])
