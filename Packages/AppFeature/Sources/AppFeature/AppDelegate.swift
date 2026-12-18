#if canImport(UIKit)
import UIKit
import UserNotifications
import NotificationsFeature
import CoreKit
import LibraryFeature

/// The app's `UIApplicationDelegate`, wired in via `@UIApplicationDelegateAdaptor`
/// in `ChapterFlowApp`.
///
/// Responsibilities:
/// - Forward APNs token registration into `APNSRegistrationBridge`.
/// - Register push notification categories at launch (idempotent, safe before auth).
/// - Implement `UNUserNotificationCenterDelegate` to:
///     • Show alerts while the app is foregrounded.
///     • Route taps + inline actions to `PushRoutingBridge` → `AppModel`.
/// - Name `QuickActionSceneDelegate` as the scene's delegate, which is where a
///   SwiftUI scene app receives Home-screen quick actions (warm and cold). This
///   class handles no quick action itself: a scene app is never sent
///   `application(_:performActionFor:)` or `launchOptions[.shortcutItem]`, and
///   a second path here could only double-route a tap.
public final class AppDelegate: NSObject, UIApplicationDelegate, @unchecked Sendable {

    private let log = AppLog(category: .notifications)

    // MARK: - Launch

    public func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Register categories before any notification can be delivered.
        PushCategoryRegistrar.registerCategories()
        // Set this delegate as the UNUserNotificationCenter delegate.
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // MARK: - Scene configuration (quick actions, CR1-release-binary-hygiene-04)

    /// Gives the connecting scene `QuickActionSceneDelegate`, which receives the
    /// quick action that launched the app (its connection options) and every tap
    /// while it runs. SwiftUI keeps hosting the window: the configuration names
    /// no storyboard and the delegate creates no window.
    public func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(
            name: nil,
            sessionRole: connectingSceneSession.role
        )
        configuration.delegateClass = QuickActionSceneDelegate.self
        return configuration
    }

    // MARK: - Background URLSession events (CL-023)

    /// The system relaunched or woke the app for a background download
    /// session's events. The handler goes to the process-wide store, where the
    /// session's own account claims it and calls it once those events are
    /// delivered — or it is released unused for an account that is not active.
    public func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundURLSessionEvents.shared.deliver(
            identifier: identifier, completionHandler: completionHandler
        )
    }

    // MARK: - APNs registration callbacks

    public func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in
            APNSRegistrationBridge.shared.didReceiveToken(deviceToken)
        }
    }

    public func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        log.error("APNs registration failed: \(error.localizedDescription)")
        Task { @MainActor in
            APNSRegistrationBridge.shared.didFailToRegister(error)
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension AppDelegate: @preconcurrency UNUserNotificationCenterDelegate {

    /// Called when a notification arrives while the app is in the foreground.
    /// It is shown (banner, badge, sound) unless the active session's owner says
    /// its claim no longer holds (`NotificationPresentationGate`): a streak
    /// warning after the server confirmed a reading today is not shown.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let identifier = notification.request.identifier
        Task { @MainActor in
            let show = await NotificationPresentationGate.shared.shouldPresent(identifier)
            completionHandler(show ? [.banner, .badge, .sound] : [])
        }
    }

    /// Called when the user taps a notification banner or an inline action button.
    /// `PushRoutingBridge` routes a tap to the `AppModel` at once; for Snooze it
    /// waits (bounded by `PushResponseDispatch.snoozeBound`) for the session
    /// owner's add to settle. The completion handler is called only after that,
    /// so iOS never suspends a background Snooze before its request is added.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            await PushRoutingBridge.shared.respond(to: response)
            completionHandler()
        }
    }
}
#endif
