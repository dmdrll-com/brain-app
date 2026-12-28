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
        .library(name: "BrainAppSupport", targets: ["BrainAppSupport"]),
        .executable(name: "Brain", targets: ["BrainApp"])
    ],
    dependencies: [.package(path: "../TinyASR")],
    targets: [
        .binaryTarget(
            name: "WhisperFramework",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/v1.7.5/whisper-v1.7.5-xcframework.zip",
            checksum: "c7faeb328620d6012e130f3d705c51a6ea6c995605f2df50f6e1ad68c59c6c4a"
        ),
        .binaryTarget(name: "CTranscribe",
            url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"),
        .target(name: "BrainCore", dependencies: [.product(name: "BrainSpeech", package: "TinyASR"), .target(name: "CTranscribe", condition: .when(platforms: [.macOS, .iOS]))]),
        .target(name: "BrainMobileCore", dependencies: ["BrainCore"]),
        .target(name: "BrainOfflineTranscription", dependencies: ["BrainCore", "WhisperFramework"]),
        .target(name: "BrainAppSupport", dependencies: ["BrainCore", "WhisperFramework"]),
        .executableTarget(
            name: "BrainApp",
            dependencies: ["BrainCore", "BrainAppSupport"]
        ),
        .testTarget(
            name: "BrainCoreTests",
            dependencies: ["BrainCore"]
        ),
        .testTarget(name: "BrainOfflineTranscriptionTests", dependencies: ["BrainOfflineTranscription"]),
        .testTarget(
            name: "BrainMobileCoreTests",
            dependencies: ["BrainMobileCore"]
        ),
        .testTarget(
            name: "BrainAppSupportTests",
            dependencies: ["BrainAppSupport"]
        )
    ]
)
