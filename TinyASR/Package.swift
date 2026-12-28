// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "TinyASR",
    platforms: [.macOS(.v15), .iOS(.v18), .watchOS(.v11)],
    products: [.library(name: "BrainSpeech", targets: ["BrainSpeech"])],
    targets: [
        .binaryTarget(name: "CTinyASR", path: ".tinyasr/CTinyASR.xcframework"),
        .target(name: "BrainSpeech", dependencies: ["CTinyASR"]),
        .testTarget(name: "BrainSpeechTests", dependencies: ["BrainSpeech"])
    ]
)
