// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LibraryFeature",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "LibraryFeature", targets: ["LibraryFeature"]),
    ],
    dependencies: [
        .package(path: "../CoreKit"),
        .package(path: "../Models"),
        .package(path: "../Networking"),
        .package(path: "../DesignSystem"),
        .package(path: "../Persistence"),
        .package(path: "../AIFeature"),
        .package(path: "../EngagementFeature"),
        .package(path: "../Fixtures"),
    ],
    targets: [
        .target(
            name: "LibraryFeature",
            dependencies: [
                "CoreKit",
                "Models",
                "Networking",
                "DesignSystem",
                "Persistence",
                .product(name: "AIFeature", package: "AIFeature"),
                .product(name: "EngagementFeature", package: "EngagementFeature"),
            ]
        ),
        // Fixtures is a preview/test-only dependency — not linked into the production target.
        .testTarget(
            name: "LibraryFeatureTests",
            dependencies: [
                "LibraryFeature",
                "Networking",
                "Persistence",
                // The offline-listening suite drives the real download producer
                // and then asks the real audio repository over the same store,
                // so it depends on AIFeature explicitly rather than relying on
                // it being reachable through LibraryFeature.
                .product(name: "AIFeature", package: "AIFeature"),
                .product(name: "Fixtures", package: "Fixtures"),
            ]
        ),
    ]
)
