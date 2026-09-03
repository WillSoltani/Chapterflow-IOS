import AuthKit
import Foundation
import Persistence

/// Lightweight presentation state with one explicit owner namespace.
///
/// Account stores use only the opaque namespace derived by `AccountContext`.
/// Guest state has a separate public namespace and never falls back to the
/// historical unprefixed keys that may contain a prior account's data.
@MainActor
struct SessionPresentationStores {
    let keyValueStore: KeyValueStore
    let preferences: AppPreferences
    let dailyGoalStore: DailyGoalStore

    static func account(
        context: AccountContext,
        defaults: UserDefaults? = nil
    ) -> SessionPresentationStores {
        make(prefix: "account.\(context.storageNamespace).", defaults: defaults)
    }

    static func guest(defaults: UserDefaults? = nil) -> SessionPresentationStores {
        make(prefix: "guest.", defaults: defaults)
    }

    private static func make(
        prefix: String,
        defaults: UserDefaults?
    ) -> SessionPresentationStores {
        SessionPresentationStores(
            keyValueStore: KeyValueStore(defaults: defaults, keyPrefix: prefix),
            preferences: AppPreferences(defaults: defaults, keyPrefix: prefix),
            dailyGoalStore: DailyGoalStore(defaults: defaults, keyPrefix: prefix)
        )
    }
}
