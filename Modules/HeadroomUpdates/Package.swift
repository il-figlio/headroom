// swift-tools-version: 5.9
import PackageDescription

// Standalone manifest for scripts/test-focused.sh. The root Package.swift builds
// the same sources and tests as targets, so keep names and settings in step.
let package = Package(
    name: "HeadroomUpdates",
    platforms: [.macOS(.v13)],
    products: [.library(name: "HeadroomUpdates", targets: ["HeadroomUpdates"])],
    targets: [
        .target(name: "HeadroomUpdates"),
        .testTarget(name: "HeadroomUpdatesChecks", dependencies: ["HeadroomUpdates"])
    ]
)
