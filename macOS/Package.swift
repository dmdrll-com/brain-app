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
        .library(name: "BrainAppSupport", targets: ["BrainAppSupport"]),
        .executable(name: "Brain", targets: ["BrainApp"])
    ],
    dependencies: [.package(path: "../TinyASR")],
    targets: [
        .target(name: "BrainCore", dependencies: [.product(name: "BrainSpeech", package: "TinyASR")]),
        .target(name: "BrainMobileCore", dependencies: ["BrainCore"]),
        .target(
            name: "BrainAppSupport", dependencies: ["BrainCore", "BrainMobileCore"],
            swiftSettings: [.define("BRAIN_LOCAL_ONLY", .when(platforms: [.macOS]))]
        ),
        .executableTarget(
            name: "BrainApp",
            dependencies: ["BrainCore", "BrainAppSupport"]
        ),
        .testTarget(
            name: "BrainCoreTests",
            dependencies: ["BrainCore"]
        ),
        .testTarget(
            name: "BrainMobileCoreTests",
            dependencies: ["BrainMobileCore"]
        ),
        .testTarget(
            name: "BrainAppTests",
            dependencies: ["BrainApp", "BrainAppSupport", "BrainCore"]
        ),
        .testTarget(
            name: "BrainAppSupportTests",
            dependencies: ["BrainAppSupport"]
        )
    ]
)
