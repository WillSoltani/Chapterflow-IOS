// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ReaderFeature",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "ReaderFeature", targets: ["ReaderFeature"]),
    ],
    dependencies: [
        .package(path: "../CoreKit"),
        .package(path: "../Models"),
        .package(path: "../DesignSystem"),
        .package(path: "../Persistence"),
        .package(path: "../Networking"),
        // Test-only: the durable reading-time proof drains the real outbox.
        .package(path: "../SyncEngine"),
    ],
    targets: [
        .target(
            name: "ReaderFeature",
            dependencies: [
                .product(name: "CoreKit", package: "CoreKit"),
                .product(name: "Models", package: "Models"),
                .product(name: "DesignSystem", package: "DesignSystem"),
                .product(name: "Persistence", package: "Persistence"),
                .product(name: "Networking", package: "Networking"),
            ]
        ),
        .testTarget(
            name: "ReaderFeatureTests",
            dependencies: [
                "ReaderFeature",
                .product(name: "CoreKit", package: "CoreKit"),
                .product(name: "DesignSystemSnapshotSupport", package: "DesignSystem"),
                .product(name: "Models", package: "Models"),
                .product(name: "Networking", package: "Networking"),
                .product(name: "Persistence", package: "Persistence"),
                .product(name: "SyncEngine", package: "SyncEngine"),
            ]
        ),
    ]
)
