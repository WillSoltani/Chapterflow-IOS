// swift-tools-version: 6.0
import PackageDescription

// SharedExtensionKit is the source the app-extension TARGETS compile directly:
// the Share and Action extensions, and — for one file — the widget extension.
// The extensions link no SPM product — an app extension in this project
// reaches the App Group and nothing else (RF4) — so the files listed below
// stay exactly where the Xcode targets, the CI planner and the App Group
// surface guard expect them, and this manifest wraps that same directory
// rather than moving anything into `Packages/`.
//
// Which target ships which file:
// - ExtensionOutboxWriter, ExtensionPayloadResolver, ExtensionTokenCheck: the
//   Share and Action extensions (scripts/add_share_action_extensions.rb,
//   scripts/add_extension_payload_resolver.rb).
// - WidgetSnapshotOwnership: the ChapterflowWidgets extension only — the owner
//   rule its timelines read the App Group through (WP-ID-01B,
//   scripts/add_w4_widget_files.rb).
//
// The package exists for one reason: the writer the extensions actually ship
// has to be executable by a test. `commitToOutbox` decides whether a reader is
// told "Saved", and before this manifest existed the only tests over that
// decision ran a SECOND implementation in `Packages/Persistence` — a textual
// drift guard stood between them and it missed a real divergence in the
// confirm check. `swift test --package-path SharedExtensionKit` now runs the
// shipping function itself, from the shipping file.
let package = Package(
    name: "SharedExtensionKit",
    // macOS is here so the tests run on the host toolchain; the extensions
    // themselves are built for iOS by the Xcode targets.
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "SharedExtensionKit", targets: ["SharedExtensionKit"]),
    ],
    targets: [
        .target(
            name: "SharedExtensionKit",
            path: ".",
            // The test target lives inside this directory, so the shipping
            // target has to say it is not one of its sources.
            exclude: ["Tests"],
            // Named one by one, not globbed: this directory is a target
            // membership list in the Xcode project too, and the two must be the
            // same set. A file added here without being added to the extension
            // target that ships it (the list above) would be tested and never
            // shipped.
            sources: [
                "ExtensionOutboxWriter.swift",
                "ExtensionPayloadResolver.swift",
                "ExtensionTokenCheck.swift",
                "WidgetSnapshotOwnership.swift",
            ]
        ),
        .testTarget(
            name: "SharedExtensionKitTests",
            dependencies: ["SharedExtensionKit"],
            path: "Tests/SharedExtensionKitTests"
        ),
    ]
)
