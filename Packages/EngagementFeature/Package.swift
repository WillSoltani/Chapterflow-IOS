// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EngagementFeature",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "EngagementFeature", targets: ["EngagementFeature"]),
    ],
    dependencies: [
        .package(path: "../CoreKit"),
        .package(path: "../Models"),
        .package(path: "../Networking"),
        .package(path: "../Persistence"),
        .package(path: "../DesignSystem"),
        // Test-only: review grades are journaled here and dispatched by
        // SyncEngine, so the durability suite drives the REAL dispatcher rather
        // than a stand-in that could drift from it. The library target below
        // does not depend on it.
        .package(path: "../SyncEngine"),
    ],
    targets: [
        .target(
            name: "EngagementFeature",
            dependencies: [
                .product(name: "CoreKit", package: "CoreKit"),
                .product(name: "Models", package: "Models"),
                .product(name: "Networking", package: "Networking"),
                .product(name: "Persistence", package: "Persistence"),
                .product(name: "DesignSystem", package: "DesignSystem"),
            ]
        ),
        .testTarget(
            name: "EngagementFeatureTests",
            dependencies: [
                "EngagementFeature",
                .product(name: "CoreKit", package: "CoreKit"),
                .product(name: "Models", package: "Models"),
                .product(name: "Networking", package: "Networking"),
                .product(name: "Persistence", package: "Persistence"),
                .product(name: "SyncEngine", package: "SyncEngine"),
                // Rendered evidence that the four deck answers ("cards due",
                // "all caught up", "you're offline", "we couldn't load your
                // cards") do not look alike (WP-SNAPSHOT-01).
                .product(name: "DesignSystemSnapshotSupport", package: "DesignSystem"),
            ]
        ),
    ]
)
