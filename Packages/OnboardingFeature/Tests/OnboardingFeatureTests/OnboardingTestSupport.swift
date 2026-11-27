import Foundation
import Testing
import CoreKit
import Networking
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

// MARK: - Cancellation-observing reminder sink

/// A reminder sink that records whether it was handed the answer from a
/// **cancelled** task.
///
/// This is the production sink's failure mode, not a synthetic one:
/// `NotificationSettingsModel.onAppear()` and `loadIfNeeded` both bail on
/// `Task.isCancelled`, after which `update(_:)` returns early on
/// `preferences == nil` and the write silently disappears. A delivery observed
/// here with `sawCancellation == true` is a delivery production would drop.
@MainActor
final class CancellationObservingReminderSink: OnboardingReminderSink {
    private(set) var sawCancellation = false
    private(set) var applyCount = 0
    private(set) var appliedHour: Int?
    private(set) var appliedMinute: Int?
    private(set) var appliedEnabled: Bool?

    func applyOnboardingReminder(hour: Int, minute: Int, enabled: Bool) async {
        if Task.isCancelled { sawCancellation = true }
        appliedHour = hour
        appliedMinute = minute
        appliedEnabled = enabled
        applyCount += 1
    }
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

// MARK: - Terms gate stubs (NL-app-store-submission-09)

extension MockOnboardingRepository {
    /// Sets what `GET` and `POST /book/me/terms` answer for a gate test. A
    /// `nil` acceptance answers the GET status for the POST as well.
    func setTermsStatus(
        _ status: TermsAcceptanceStatus,
        acceptance: TermsAcceptanceStatus? = nil,
        fetchError: (any Error)? = nil,
        acceptError: (any Error)? = nil
    ) {
        stubbedTermsStatus = status
        stubbedAcceptanceStatus = acceptance
        termsStatusShouldThrow = fetchError
        acceptTermsShouldThrow = acceptError
    }
}

/// Terms statuses in the deployed route's shape (`terms-consent-core.ts` :218-231).
enum TermsStatusFixture {
    static func status(version: String? = "shown-version", terms: Bool?, conduct: Bool?) -> TermsAcceptanceStatus {
        TermsAcceptanceStatus(currentTermsVersion: version, requiresTermsAcceptance: terms, requiresConductAcceptance: conduct)
    }

    static let bothRequired = status(terms: true, conduct: true)
    static let accepted = status(terms: false, conduct: false)
}
