// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DesignSystem",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "DesignSystem", targets: ["DesignSystem"]),
        // Test-support only: the shared, fail-closed snapshot harness. Feature
        // test targets link this so the designed states they ship are pinned by
        // the SAME rules the DesignSystem gallery is, instead of each package
        // growing its own comparison with its own tolerance. Nothing in the app
        // links it.
        .library(name: "DesignSystemSnapshotSupport", targets: ["DesignSystemSnapshotSupport"]),
    ],
    targets: [
        .target(name: "DesignSystem"),
        .target(name: "DesignSystemSnapshotSupport"),
        .testTarget(name: "DesignSystemTests", dependencies: ["DesignSystem"]),
        // Snapshot / render tests — run on macOS via `swift test`.
        // Generate references: SNAPSHOT_RECORD=1 swift test --filter "DesignSystemSnapshotTests"
        .testTarget(
            name: "DesignSystemSnapshotTests",
            dependencies: ["DesignSystem", "DesignSystemSnapshotSupport"],
            path: "Tests/DesignSystemSnapshotTests"
        ),
    ]
)
