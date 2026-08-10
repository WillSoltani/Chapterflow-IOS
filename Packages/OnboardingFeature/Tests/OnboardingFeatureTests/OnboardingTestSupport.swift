import Foundation
import Testing
import CoreKit
import Persistence
@testable import OnboardingFeature

// MARK: - Shared onboarding test harness

/// Account-scoped store fixtures shared by the onboarding suites.
///
/// Every store is built with the same `account.<id>.` / `guest.` key prefix the
/// composition root uses, so an isolation assertion here exercises the real
/// namespace layout rather than a test-only stand-in.
@MainActor
struct OnboardingTestAccount {
    let defaults: UserDefaults
    let prefix: String

    var preferences: AppPreferences { AppPreferences(defaults: defaults, keyPrefix: prefix) }
    var goalStore: DailyGoalStore { DailyGoalStore(defaults: defaults, keyPrefix: prefix) }
    var draftStore: OnboardingDraftStore {
        OnboardingDraftStore(store: KeyValueStore(defaults: defaults, keyPrefix: prefix))
    }
}

/// A disposable `UserDefaults` suite holding one or more accounts plus guest state.
@MainActor
final class OnboardingTestEnvironment {
    let defaults: UserDefaults
    let suiteName: String

    init() {
        suiteName = "com.cf.tests.onb.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    func account(_ id: String) -> OnboardingTestAccount {
        OnboardingTestAccount(defaults: defaults, prefix: "account.\(id).")
    }

    func guest() -> OnboardingTestAccount {
        OnboardingTestAccount(defaults: defaults, prefix: "guest.")
    }

    func tearDown() { defaults.removePersistentDomain(forName: suiteName) }
}

@MainActor
func makeOnboardingModel(
    _ account: OnboardingTestAccount,
    repository: MockOnboardingRepository,
    preferences: AppPreferences? = nil,
    reminderSink: (any OnboardingReminderSink)? = nil,
    notificationsGranted: Bool = true
) -> OnboardingModel {
    OnboardingModel(
        preferences: preferences ?? account.preferences,
        repository: repository,
        goalStore: account.goalStore,
        draftStore: account.draftStore,
        workPermit: SessionWorkPermit(),
        reminderSink: reminderSink,
        requestNotificationAuthorization: { notificationsGranted }
    )
}
