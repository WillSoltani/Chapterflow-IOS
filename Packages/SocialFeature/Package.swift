// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SocialFeature",
    defaultLocalization: "en",
    // macOS declared so AppFeature (which depends on us) can build and test on the host toolchain.
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "SocialFeature", targets: ["SocialFeature"]),
    ],
    dependencies: [
        .package(path: "../CoreKit"),
        .package(path: "../Models"),
        .package(path: "../Networking"),
        .package(path: "../DesignSystem"),
        // Safety work is durable user work: blocks and reports are journaled into
        // the shared PendingMutation outbox (WP-SYNC-03) so they survive a kill,
        // and their server answers are read from MutationOutcomeLedger rather than
        // inferred. Same arrangement EngagementFeature uses for review grades.
        .package(path: "../Persistence"),
    ],
    targets: [
        .target(
            name: "SocialFeature",
            dependencies: [
                "CoreKit",
                "Models",
                "Networking",
                "DesignSystem",
                "Persistence",
            ]
        ),
        .testTarget(
            name: "SocialFeatureTests",
            dependencies: [
                "SocialFeature",
                "Networking",
                "CoreKit",
                "Persistence",
                // The safety surfaces are asserted through the DesignSystem state
                // values they render, so a failure that only exists in a model
                // cannot pass as a failure the user is shown.
                "DesignSystem",
                // ...and through rendered pixels, so two safety facts that must
                // not look alike are proved to not look alike (WP-SNAPSHOT-01).
                .product(name: "DesignSystemSnapshotSupport", package: "DesignSystem"),
            ]
        ),
    ]
)
