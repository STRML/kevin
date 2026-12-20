// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "HeelerOverlay",
    platforms: [
        .iOS(.v18),
    ],
    products: [
        // Pure-Swift dynamic framework shared between Kevin.app and the lazily
        // dlopen'd HeelerOverlayRuntime.framework (zero Go/Rust/C++).
        .library(name: "HeelerOverlay", type: .dynamic, targets: ["HeelerOverlay"]),
    ],
    targets: [
        .target(
            name: "HeelerOverlay"
        ),
    ]
)
