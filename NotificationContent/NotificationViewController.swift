import UIKit
import UserNotifications
import UserNotificationsUI
import SwiftUI
import RichNotificationCore

/// Notification Content Extension — the expanded view of an `ACHIEVEMENT`
/// push (the server's category for `badge_earned`, `push-payload-core.ts:112-131`;
/// `Info.plist` `UNNotificationExtensionCategory`).
///
/// It renders only what the push carries: the alert title and body, and the
/// badge identifier from the nested `data.badgeId` (`push-payload-core.ts:128-135`).
/// A missing field falls back to the alert text; there is no placeholder name
/// and no empty badge (RF4 — never touches SwiftData or the network).
final class NotificationViewController: UIViewController, UNNotificationContentExtension {

    private var hostingController: UIHostingController<BadgeCelebrationView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
    }

    func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        let payload = PushPayloadParser.parse(content.userInfo)

        let celebrationView = BadgeCelebrationView(
            alertTitle: content.title,
            alertBody: content.body,
            badgeId: payload.badgeId
        )

        if let existing = hostingController {
            existing.rootView = celebrationView
        } else {
            let hosting = UIHostingController(rootView: celebrationView)
            addChild(hosting)
            hosting.view.frame = view.bounds
            hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hosting.view.backgroundColor = .clear
            view.addSubview(hosting.view)
            hosting.didMove(toParent: self)
            hostingController = hosting
        }

        preferredContentSize = CGSize(width: view.bounds.width, height: 260)
    }
}
