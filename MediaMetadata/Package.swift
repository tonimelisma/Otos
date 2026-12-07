// swift-tools-version: 6.0

import PackageDescription

/// MediaMetadata, Otos's byte parser (docs/mediametadata.md, ADR 0079). The app links it as a
/// local package; CI also builds and tests it on Linux, which needs no platform entry.
let package = Package(
    name: "MediaMetadata",
    platforms: [
        .macOS("27.0"), // the app's deployment target
    ],
    products: [
        .library(
            name: "MediaMetadata",
            targets: ["MediaMetadata"]
        ),
    ],
    targets: [
        // Swift 6 language mode: value types and synchronous parsing, so strict concurrency
        // costs nothing and the execution contract is compiler-checked.
        .target(name: "MediaMetadata"),
        .testTarget(
            name: "MediaMetadataTests",
            dependencies: ["MediaMetadata"]
        ),
    ]
)
