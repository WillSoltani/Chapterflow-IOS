import Foundation

#if canImport(UIKit)
import UserNotifications

/// Registers the app's `UNNotificationCategory` set with the system at launch.
///
/// A thin UIKit adapter over the platform-neutral ``PushCategoryTable``: the
/// category identifiers (the server's `aps.category` strings, OD-14), their
/// actions and what each action does all live in that table, where host
/// `swift test` checks them. This file only turns the table into UIKit objects.
///
/// Category registration is idempotent and does not need notification
/// permission. No category sets `customDismissAction`, so a dismissal never
/// reaches the delegate as an action.
public enum PushCategoryRegistrar {

    /// Registers every category in ``PushCategoryTable/registered``.
    /// Safe to call more than once — the system replaces the previous set.
    public static func registerCategories() {
        UNUserNotificationCenter.current().setNotificationCategories(allCategories)
    }

    static var allCategories: Set<UNNotificationCategory> {
        Set(PushCategoryTable.registered.map(category(for:)))
    }

    private static func category(for spec: PushCategorySpec) -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: spec.identifier,
            actions: spec.actions.map(action(for:)),
            intentIdentifiers: [],
            options: []
        )
    }

    private static func action(for spec: PushActionSpec) -> UNNotificationAction {
        UNNotificationAction(
            identifier: spec.identifier,
            title: spec.title,
            options: spec.opensApp ? [.foreground] : []
        )
    }
}
#endif
