// swift-tools-version: 6.0
import PackageDescription

// Platforms are exactly the ones CI builds: macOS (swift build + swift test) and iOS Simulator
// (xcodebuild of both modules). The library has no app or executable target; the runnable
// demo lives in its own repository (anti-entropy-sync-kit-demo-app).
let package = Package(
    name: "AntiEntropySync",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AntiEntropySync", targets: ["AntiEntropySync"]),
        .library(name: "AntiEntropySyncUI", targets: ["AntiEntropySyncUI"]),
    ],
    targets: [
        .target(name: "AntiEntropySync"),
        .target(name: "AntiEntropySyncUI", dependencies: ["AntiEntropySync"]),
        .testTarget(name: "AntiEntropySyncTests", dependencies: ["AntiEntropySync", "AntiEntropySyncUI"]),
    ]
)
