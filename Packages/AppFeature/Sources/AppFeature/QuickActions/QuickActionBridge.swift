import Foundation

/// Carries one Home-screen quick action from the scene that received it to `AppModel`.
///
/// A SwiftUI scene app is sent quick actions through its SCENE, never through
/// `UIApplicationDelegate`: a warm tap arrives at
/// `windowScene(_:performActionFor:completionHandler:)` and a tap that launches
/// the app arrives in the scene's connection options. `QuickActionSceneDelegate`
/// receives both and writes the item's type here exactly once, through
/// ``QuickActionSceneDelivery``; `AppModel.consumeQuickAction()` reads and clears
/// it on the activation seam (cold launch and every foreground).
///
/// Platform-neutral on purpose: it holds a string, so the routing it feeds runs
/// under the macOS `swift test` lane rather than compiling away there.
///
/// Thread-safety: the writer (the scene delegate) and the reader (`@MainActor`
/// `AppModel`) both run on the main thread, so `@unchecked Sendable` is safe.
public final class QuickActionBridge: @unchecked Sendable {
    public static let shared = QuickActionBridge()

    /// Tests use a bridge of their own; production uses ``shared``.
    init() {}

    /// The `UIApplicationShortcutItem.type` string from the most-recent tap.
    /// Cleared by `AppModel.consumeQuickAction()` after routing.
    var pendingShortcutType: String?

    /// Records a delivered tap. A type this build does not declare is not kept:
    /// there is nothing honest to open for it. Returns whether it was kept.
    @discardableResult
    func deliver(shortcutType: String) -> Bool {
        guard ShortcutType.declared.contains(shortcutType) else { return false }
        pendingShortcutType = shortcutType
        return true
    }

    /// Hands back the pending type and clears it, so a later activation finds
    /// nothing to replay (exactly once).
    func takePendingShortcutType() -> String? {
        defer { pendingShortcutType = nil }
        return pendingShortcutType
    }
}

// MARK: - Shortcut type constants

extension QuickActionBridge {
    /// The static items `Config/Info.plist` declares under
    /// `UIApplicationShortcutItems`, and nothing else. `QuickActionTests` reads the
    /// plist and fails if the two sets differ or an item has no honest route.
    ///
    /// "Ask the Book" (`com.chapterflow.ios.ask`) was removed: Ask is book-scoped
    /// (OD-09), so there is no book-independent screen for it to open.
    enum ShortcutType {
        static let continueReading = "com.chapterflow.ios.continue-reading"
        static let reviews         = "com.chapterflow.ios.reviews"

        static let declared: Set<String> = [continueReading, reviews]
    }
}
