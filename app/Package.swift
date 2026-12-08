// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WhisperJet",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "WhisperJet",
            path: "Sources/WhisperJet"
        )
    ]
)
