// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Brain",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .watchOS(.v11)
    ],
    products: [
        .library(name: "BrainCore", targets: ["BrainCore"]),
        .library(name: "BrainMobileCore", targets: ["BrainMobileCore"]),
        .library(name: "BrainOfflineTranscription", targets: ["BrainOfflineTranscription"]),
    ],
    dependencies: [.package(path: "../TinyASR")],
    targets: [
        .target(name: "BrainCore", dependencies: [.product(name: "BrainSpeech", package: "TinyASR")]),
        .target(name: "BrainMobileCore", dependencies: ["BrainCore"]),
        .target(name: "BrainOfflineTranscription", dependencies: ["BrainCore"]),
        .testTarget(
            name: "BrainCoreTests",
            dependencies: ["BrainCore"]
        ),
        .testTarget(name: "BrainOfflineTranscriptionTests", dependencies: ["BrainOfflineTranscription"]),
        .testTarget(
            name: "BrainMobileCoreTests",
            dependencies: ["BrainMobileCore"]
        ),
    ]
)
