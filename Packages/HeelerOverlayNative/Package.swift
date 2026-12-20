// swift-tools-version: 6.2

import PackageDescription

// The native libraries (CTailscale, CZeroTier, CEasyTier) are built and
// published by https://github.com/ZingerLittleBee/heeler-overlay-natives (ADR 0021).
//
// Upgrade with `scripts/use-overlay-natives-release.sh <version>` (repository
// root). Always depend on an exact release; never on a branch or a range.
let nativesDependency: Package.Dependency =
    .package(url: "https://github.com/ZingerLittleBee/heeler-overlay-natives.git", exact: "1.1.0")

let package = Package(
    name: "HeelerOverlayNative",
    platforms: [
        .iOS(.v18),
    ],
    products: [
        .library(name: "HeelerOverlayNative", targets: ["HeelerOverlayNative"]),
    ],
    dependencies: [
        nativesDependency,
        .package(path: "../HeelerOverlay"),
    ],
    targets: [
        .target(
            name: "CHeelerOverlaySupport",
            dependencies: [
                .product(name: "CZeroTier", package: "heeler-overlay-natives"),
            ]
        ),
        .target(
            name: "HeelerOverlayNative",
            dependencies: [
                .product(name: "HeelerOverlay", package: "HeelerOverlay"),
                .product(name: "CTailscale", package: "heeler-overlay-natives"),
                .product(name: "CZeroTier", package: "heeler-overlay-natives"),
                .product(name: "CEasyTier", package: "heeler-overlay-natives"),
                "CHeelerOverlaySupport",
            ],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedLibrary("resolv"),
                .linkedLibrary("c++"),
            ]
        ),
        .testTarget(
            name: "HeelerOverlayTests",
            dependencies: [
                .product(name: "HeelerOverlay", package: "HeelerOverlay"),
                "HeelerOverlayNative",
                "CHeelerOverlaySupport",
                .product(name: "CZeroTier", package: "heeler-overlay-natives"),
            ]
        ),
    ]
)
