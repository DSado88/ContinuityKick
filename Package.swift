// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ContinuityKick",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "ContinuityKick",
            path: "Sources/ContinuityKick"
        )
    ]
)
