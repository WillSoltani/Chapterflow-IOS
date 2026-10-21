// swift-tools-version: 6.0
import PackageDescription

// SharedExtensionKit is the source the Share and Action extension TARGETS
// compile directly. The extensions link no SPM product — an app extension in
// this project reaches the App Group and nothing else (RF4) — so the files
// listed below stay exactly where the Xcode targets, the CI planner and the
// App Group surface guard expect them, and this manifest wraps that same
// directory rather than moving anything into `Packages/`.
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
            // same set. A file added here without being added to both extension
            // targets would be tested and never shipped.
            sources: [
                "ExtensionOutboxWriter.swift",
                "ExtensionPayloadResolver.swift",
                "ExtensionTokenCheck.swift",
            ]
        ),
        .testTarget(
            name: "SharedExtensionKitTests",
            dependencies: ["SharedExtensionKit"],
            path: "Tests/SharedExtensionKitTests"
        ),
    ]
)
