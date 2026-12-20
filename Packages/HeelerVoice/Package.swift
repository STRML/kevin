// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "HeelerVoice",
    platforms: [
        .iOS(.v18),
    ],
    products: [
        .library(name: "HeelerVoice", targets: ["HeelerVoice"]),
    ],
    dependencies: [
        // Pin FluidAudio v0.18.7 (Apache-2.0) with only the TTS trait enabled,
        // dropping NemoTextProcessing (~8 MB FST tables + Rust) and Diarizer.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            revision: "a4a2679591e9c9c2fa73c417f60c5cdc1930bdfb",
            traits: ["TTS"]
        ),
    ],
    targets: [
        .target(
            name: "HeelerVoice",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
    ]
)
