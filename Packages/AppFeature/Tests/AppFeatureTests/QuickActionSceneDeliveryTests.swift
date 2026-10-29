import Foundation
import Testing
@testable import AppFeature

// MARK: - CR1-release-binary-hygiene-04 — quick actions arrive through the scene
//
// A SwiftUI scene app is never sent `application(_:performActionFor:)` or
// `launchOptions[.shortcutItem]`: a warm tap arrives at the scene delegate's
// `windowScene(_:performActionFor:completionHandler:)` and a cold one in its
// connection options. At the base the app handled only the two app-delegate
// paths, so every press was lost.
//
// What runs where: `QuickActionSceneDelivery` (the scene delegate's whole job)
// and the routing it feeds are platform-neutral and run under the macOS
// `swift test` lane. The UIKit delegate and `AppDelegate` cannot be driven
// here — a `UIWindowScene` or `UISceneSession` cannot be constructed in a unit
// test — so their two hooks are pinned on the source. A real press on the Home
// screen is UNEVALUABLE on the simulator lanes (W9 device checklist).

@Suite("CR1-04 — quick actions arrive through the scene")
@MainActor
struct QuickActionSceneDeliveryTests {

    @Test("a warm scene action reaches the bridge")
    func warmSceneActionReachesTheBridge() throws {
        let bridge = QuickActionBridge()
        #expect(QuickActionSceneDelivery.warm(shortcutType: QuickActionBridge.ShortcutType.reviews, into: bridge))
        #expect(bridge.pendingShortcutType == QuickActionBridge.ShortcutType.reviews)
        // A removed item is answered `false` and does not displace the tap.
        #expect(!QuickActionSceneDelivery.warm(shortcutType: "com.chapterflow.ios.ask", into: bridge))
        #expect(bridge.pendingShortcutType == QuickActionBridge.ShortcutType.reviews)

        let hook = try QuickActionSources.declaration(
            "func windowScene(", in: "QuickActions/QuickActionSceneDelegate.swift"
        )
        #expect(hook.contains("performActionFor shortcutItem: UIApplicationShortcutItem"))
        #expect(hook.contains("completionHandler(QuickActionSceneDelivery.warm(shortcutType: shortcutItem.type))"))
    }

    @Test("a cold connection shortcut is captured once and routed once")
    func coldConnectionShortcutIsCapturedOnce() async throws {
        let bridge = QuickActionBridge()
        QuickActionSceneDelivery.coldLaunch(shortcutType: nil, into: bridge)
        #expect(bridge.pendingShortcutType == nil)
        QuickActionSceneDelivery.coldLaunch(shortcutType: QuickActionBridge.ShortcutType.reviews, into: bridge)
        #expect(bridge.pendingShortcutType == QuickActionBridge.ShortcutType.reviews)
        // A scene that connects without an item never clears a waiting tap.
        QuickActionSceneDelivery.coldLaunch(shortcutType: nil, into: bridge)
        #expect(bridge.pendingShortcutType == QuickActionBridge.ShortcutType.reviews)

        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "qa-cold")
        model.consumeQuickAction(from: bridge, snapshot: QuickActionSnapshot.empty())
        #expect(model.selectedTab == .reviews)
        model.selectedTab = .home
        model.consumeQuickAction(from: bridge, snapshot: QuickActionSnapshot.empty())
        #expect(model.selectedTab == .home)     // the second activation replays nothing

        let hook = try QuickActionSources.declaration("func scene(", in: "QuickActions/QuickActionSceneDelegate.swift")
        #expect(hook.contains("willConnectTo session: UISceneSession"))
        #expect(hook.contains("QuickActionSceneDelivery.coldLaunch(shortcutType: connectionOptions.shortcutItem?.type)"))

        // One path in: the app delegate no longer writes the bridge, so a tap
        // cannot be routed twice.
        let delegate = QuickActionSources.code(of: try QuickActionSources.text(atSourcePath: "AppDelegate.swift"))
        #expect(!delegate.contains("QuickActionBridge"))
        #expect(!delegate.contains(".shortcutItem"))
        #expect(!delegate.contains("performActionFor"))
    }

    @Test("the app delegate configures the quick-action scene delegate")
    func appDelegateConfiguresTheQuickActionSceneDelegate() throws {
        let hook = try QuickActionSources.declaration(
            "configurationForConnecting connectingSceneSession: UISceneSession", in: "AppDelegate.swift"
        )
        #expect(hook.contains("UISceneConfiguration("))
        #expect(hook.contains("sessionRole: connectingSceneSession.role"))
        #expect(hook.contains("configuration.delegateClass = QuickActionSceneDelegate.self"))
        #expect(!hook.contains("storyboard"))

        // It must not replace SwiftUI's window hosting, and it emits nothing
        // (the diagnostic census lists no such emitter).
        let scene = QuickActionSources.code(of: try QuickActionSources.text(atSourcePath: "QuickActions/QuickActionSceneDelegate.swift"))
        #expect(scene.contains("final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate"))
        for forbidden in ["UIWindow(", "var window", "rootViewController", "makeKeyAndVisible",
                          "Logger", "os_log", "AppLog", "print("] {
            #expect(!scene.contains(forbidden), "the scene delegate contains \(forbidden)")
        }

        // One scene per process: the manifest still says so.
        let plist = try QuickActionSources.infoPlist()
        let manifest = try #require(plist["UIApplicationSceneManifest"] as? [String: Any])
        #expect(manifest["UIApplicationSupportsMultipleScenes"] as? Bool == false)
        #expect(manifest["UISceneConfigurations"] == nil)
    }
}

// MARK: - Source access

/// Reads the shipped sources and plist the quick-action pins are about.
enum QuickActionSources {
    static let sourcesRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AppFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // AppFeature (package)
        .appending(path: "Sources/AppFeature")

    static let repositoryRoot = sourcesRoot
        .deletingLastPathComponent()   // Sources
        .deletingLastPathComponent()   // AppFeature
        .deletingLastPathComponent()   // Packages
        .deletingLastPathComponent()   // repository

    static func text(atSourcePath path: String) throws -> String {
        try String(contentsOf: sourcesRoot.appending(path: path), encoding: .utf8)
    }

    static func text(atRepositoryPath path: String) throws -> String {
        try String(contentsOf: repositoryRoot.appending(path: path), encoding: .utf8)
    }

    static func infoPlist() throws -> [String: Any] {
        let data = try Data(contentsOf: repositoryRoot.appending(path: "Config/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: Any])
    }

    /// Every product `.swift` file of AppFeature, as text.
    static func appFeatureSourceTexts() throws -> [String] {
        let walker = FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil)
        return try (walker?.compactMap { $0 as? URL } ?? [])
            .filter { $0.pathExtension == "swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
    }

    /// Source with comment lines removed, so prose is never taken for code.
    static func code(of source: String) -> String {
        source.components(separatedBy: .newlines)
            .filter {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return !line.hasPrefix("//") && !line.hasPrefix("*")
            }
            .joined(separator: "\n")
    }

    /// The comment-stripped declaration that starts at `marker`: its signature
    /// and its brace-balanced body. Throws when the marker is absent, so a
    /// deleted hook fails rather than passes.
    static func declaration(_ marker: String, in path: String) throws -> String {
        let source = code(of: try text(atSourcePath: path))
        let start = try #require(source.range(of: marker), "\(path) has no \(marker)")
        var depth = 0
        var index = start.lowerBound
        while index < source.endIndex {
            switch source[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(source[start.lowerBound...index]) }
            default: break
            }
            index = source.index(after: index)
        }
        Issue.record("\(path): \(marker) has no closed body")
        return ""
    }
}
