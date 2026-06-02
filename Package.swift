// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ContinuityKick",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure, testable logic — no AppKit/AVFoundation dependency.
        .target(
            name: "ContinuityKickCore",
            path: "Sources/ContinuityKickCore"
        ),
        // Thin AppKit/AVFoundation shell that drives the core.
        .executableTarget(
            name: "ContinuityKick",
            dependencies: ["ContinuityKickCore"],
            path: "Sources/ContinuityKick"
        ),
        .testTarget(
            name: "ContinuityKickCoreTests",
            dependencies: ["ContinuityKickCore"],
            path: "Tests/ContinuityKickCoreTests"
        ),
    ]
)
