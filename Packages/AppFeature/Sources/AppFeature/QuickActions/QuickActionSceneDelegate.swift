#if canImport(UIKit)
import UIKit

// MARK: - QuickActionSceneDelegate (CR1-release-binary-hygiene-04)

/// Receives Home-screen quick actions the way a scene-based SwiftUI app is sent them.
///
/// `AppDelegate.application(_:configurationForConnecting:options:)` names this
/// class as the scene's delegate. SwiftUI still creates and hosts the window for
/// `ChapterFlowApp`'s `WindowGroup`: this class declares no `window`, builds no
/// view and overrides no lifecycle call SwiftUI relies on. It forwards exactly two
/// things, each into ``QuickActionBridge`` exactly once:
///
/// - a tap while the app runs (`windowScene(_:performActionFor:completionHandler:)`);
/// - the tap that launched the app (`connectionOptions.shortcutItem`, which a scene
///   app receives instead of `launchOptions[.shortcutItem]`).
///
/// `UIApplicationSupportsMultipleScenes` stays `NO` (`Config/Info.plist`), so one
/// scene connects per process.
@MainActor
final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        QuickActionSceneDelivery.coldLaunch(shortcutType: connectionOptions.shortcutItem?.type)
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(QuickActionSceneDelivery.warm(shortcutType: shortcutItem.type))
    }
}
#endif

// MARK: - QuickActionSceneDelivery

/// What the scene delegate does with a delivered item, kept free of UIKit so the
/// macOS `swift test` lane runs it (`QuickActionSceneDeliveryTests`).
@MainActor
enum QuickActionSceneDelivery {
    /// The connection options of a cold launch: an item when a quick action
    /// launched the app, `nil` otherwise. `nil` writes nothing, so a scene that
    /// connects without one never clears a tap already waiting.
    static func coldLaunch(shortcutType: String?, into bridge: QuickActionBridge = .shared) {
        guard let shortcutType else { return }
        bridge.deliver(shortcutType: shortcutType)
    }

    /// A tap while the app runs. The return value is the scene's
    /// `completionHandler` answer: whether the item is one this build handles.
    @discardableResult
    static func warm(shortcutType: String, into bridge: QuickActionBridge = .shared) -> Bool {
        bridge.deliver(shortcutType: shortcutType)
    }
}
