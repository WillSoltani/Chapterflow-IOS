import CoreKit
import EngagementFeature
import Foundation
import Models
@testable import NotificationsFeature
import Testing
@preconcurrency import UserNotifications
@testable import AppFeature

// MARK: - The notification session's honesty gaps (V5-29 parts 2, 4 and 5)

/// Carried from wave 5 (W5-NOTIFY-PUSH report §6/§8), on the owner the session
/// graph composes (`NotificationOwnerHarness` builds it as
/// `SessionNotifications.make` does, with every outside dependency faked).
/// Part 2: an older build's `commitment_followup_<id>` request goes at
/// activation, not at session end. Part 4: session end does not wait out a
/// settings GET that never answers. Part 5: a presentation check cancelled at
/// its bound acts on nothing, even when its source swallows the cancellation.
@Suite("Notification session honesty", .serialized)
@MainActor
struct SessionNotificationsHonestyTests {

    /// Red-team H.
    @Test("activation removes an older build's commitment_followup_ requests and nothing else")
    func activationRemovesLegacyCommitmentFollowups() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences())
        let followUp = harness.now.addingTimeInterval(2 * 86_400)
        harness.sources.setCommitments(.success([NotificationOwnerHarness.commitment("c1", followUp: followUp)]))
        try await harness.seedPending([
            "commitment_followup_c1", LocalNotificationID.commitment("c1"), "review-due-1", "server-push-1",
        ])

        harness.owner.activate()
        await harness.owner.waitUntilIdle()

        #expect(!harness.center.hasPending(id: "commitment_followup_c1"), "the legacy request stays beside its replacement")
        #expect(harness.center.hasPending(id: LocalNotificationID.commitment("c1")))
        #expect(harness.center.hasPending(id: "review-due-1"), "activation removed a review-due- request")
        #expect(harness.center.hasPending(id: "server-push-1"), "activation removed a request it does not own")
        #expect(harness.owner.completedPasses >= 1)
        await harness.owner.invalidate()
    }

    /// Red-team J.
    @Test("session end does not wait on a settings request that never answers, and its pass stays a no-op")
    func sessionEndDoesNotWaitOnAnUnansweredSettingsRequest() async throws {
        let defaults = try #require(UserDefaults(suiteName: "cf-notify-honesty-\(UUID().uuidString)"))
        let settings = NeverAnsweringPreferencesRepository()
        let harness = NotificationOwnerHarness(
            preferences: NotificationPreferences(),
            snooze: makeTestSnoozeResponder(defaults: defaults),
            settingsRepository: settings
        )
        defer { settings.answer(with: NotificationPreferences(readingReminderEnabled: true, reminderTimeLocal: "21:00")) }
        harness.owner.activate()
        #expect(await stackEventually { settings.fetches == 1 }, "the activation pass never asked for the settings")

        let owner = harness.owner
        // The GET never answers before this line, so any finite bound proves the point.
        // Generous, because a sibling test can hold the main actor for seconds.
        let started = ContinuousClock.now
        let outcome = await BoundedSettlement.run(within: .seconds(30)) { await owner.invalidate() }
        #expect(outcome == .settled, "session end waited on a settings GET that never answered")
        #expect(ContinuousClock.now - started < .seconds(30))

        // The GET answers after the session ended: the pass that owned it
        // schedules nothing and records no Snooze quiet hours.
        settings.answer(with: NotificationPreferences(readingReminderEnabled: true, reminderTimeLocal: "21:00"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.owner.completedPasses == 0, "a pass ran to the scheduler after the session ended")
        #expect(harness.center.addedRequests.isEmpty)
        #expect(defaults.data(forKey: NotificationSnoozeResponder.recordKey) == nil, "a Snooze record outlived the session")
    }

    /// Red-team K.
    @Test("a presentation check cancelled at its bound schedules nothing, though its source swallows the cancellation")
    func cancelledPassSchedulesNothingWhenSourcesSwallowCancellation() async throws {
        let defaults = try #require(UserDefaults(suiteName: "cf-notify-honesty-\(UUID().uuidString)"))
        let now = NotificationOwnerHarness.morning()
        let streak = SwallowingStreakSource(now: now)
        let harness = NotificationOwnerHarness(
            preferences: NotificationPreferences(streakReminderEnabled: true),
            snooze: makeTestSnoozeResponder(defaults: defaults),
            now: now,
            reminderSources: SessionReminderSources(streak: streak.read, dueReviews: { nil }, commitments: { [] })
        )
        harness.owner.activate()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.streakAtRisk) })
        await harness.owner.waitUntilIdle()
        let passes = harness.owner.completedPasses
        let removals = harness.center.removedIdentifierBatches.count
        defaults.removeObject(forKey: NotificationSnoozeResponder.recordKey)

        // The warning fires in the foreground; the check's streak read outlives
        // the gate's bound, which cancels it and shows the warning.
        streak.arm()
        #expect(await harness.presentation.shouldPresent(LocalNotificationID.streakAtRisk, bound: .milliseconds(200)))
        #expect(await stackEventually { streak.returnedAfterCancel == 1 }, "the cancelled read never returned")
        try await Task.sleep(for: .milliseconds(300))
        await harness.owner.waitUntilIdle()

        #expect(harness.owner.completedPasses == passes, "a cancelled check ran a pass to the scheduler")
        #expect(harness.center.removedIdentifierBatches.count == removals, "a cancelled check withdrew a request")
        #expect(harness.center.hasPending(id: LocalNotificationID.streakAtRisk))
        #expect(defaults.data(forKey: NotificationSnoozeResponder.recordKey) == nil, "a cancelled check wrote a Snooze record")

        // The drain pass: cancelled by session end while its inputs load, it
        // makes no scheduler call either.
        harness.background.fire()
        try await Task.sleep(for: .milliseconds(200))
        await harness.owner.invalidate()
        #expect(streak.returnedAfterCancel == 2, "the pass was not reading its inputs when the session ended")
        #expect(harness.owner.completedPasses == passes, "a pass cancelled at session end reached the scheduler")
    }

    @Test("the session wires Turn On Notifications to its registration manager, and only a tap asks iOS")
    func turnOnNotificationsReachesTheRegistrationManager() async throws {
        let authorizer = GrantingTestAuthorizer()
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(), authorizer: authorizer)
        // A token an earlier launch stored: the registration path sends it to the
        // server again, so a run of that path is visible without APNs.
        harness.seedAcknowledgedToken("ab12")
        harness.owner.activate()
        await harness.owner.waitUntilIdle()
        await harness.owner.apnsManager.waitForPendingOperations()
        #expect(harness.owner.settingsModel.offersPermissionRequest)
        #expect(await authorizer.requests == 0, "iOS was asked without a tap")

        await harness.owner.settingsModel.requestPermission()
        await harness.owner.apnsManager.waitForPendingOperations()

        #expect(await authorizer.requests == 1)
        #expect(harness.owner.apnsManager.pushStatus == .authorized)
        #expect(harness.owner.apnsManager.registrationState == .registered)
        #expect(harness.owner.settingsModel.permissionStatus == .authorized)
        await harness.owner.settingsModel.waitForPendingSave()
        #expect(harness.preferences.savedPatches == [NotificationPreferencesPatch(channelsPush: true)])
        await harness.owner.invalidate()
    }

    /// Finishing onboarding clears the durable record of the answer, so the
    /// answer must be in the account's store before any request is waited for.
    @Test("an onboarding answer is kept on the device before the server's settings answer")
    func onboardingAnswerIsKeptBeforeTheSettingsAnswer() async throws {
        let settings = NeverAnsweringPreferencesRepository()
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(), settingsRepository: settings)
        let model = harness.owner.settingsModel
        harness.owner.activate()
        #expect(await stackEventually { settings.fetches == 1 })

        let handOff = Task {
            await OnboardingReminderBridge(settings: model).applyOnboardingReminder(hour: 7, minute: 30, enabled: true)
        }
        #expect(await stackEventually { model.hasUnsyncedChanges }, "the answer waits for a request it may never outlive")
        #expect(model.preferences == nil, "unknown preferences were shown")

        settings.answer(with: NotificationPreferences())
        await handOff.value
        #expect(model.preferences?.channels.push == true)
        #expect(model.preferences?.reminderTimeLocal == "07:30")
        #expect(model.preferences?.readingReminderEnabled == true)
        await harness.owner.invalidate()
    }

    /// Only the server's last active day counts, and only a passed quiz moves
    /// it: minutes read today must not withdraw tonight's streak warning.
    @Test("minutes read today do not count as today's streak activity")
    func minutesReadTodayKeepTheStreakWarning() {
        let now = NotificationOwnerHarness.morning()
        let today = NotificationOwnerHarness.dayKey(now)
        func confirmed(lastActive: String) -> ConfirmedStreak? {
            ConfirmedStreak(EngagementRead(
                value: StreakState(
                    currentStreak: 4, longestStreak: 9, streakShieldsHeld: 0, lastActivityDate: lastActive,
                    streakHistory: nil, consistencyLast30: [StreakDay(date: today, minutesRead: 25)]
                ),
                fetchedAt: now, isFromCache: false
            ), now: now)
        }
        #expect(confirmed(lastActive: NotificationOwnerHarness.dayKey(now.addingTimeInterval(-86_400)))?.readToday == false)
        #expect(confirmed(lastActive: today)?.readToday == true)
    }
}

/// A permission iOS was never asked for, which the reader grants when asked.
actor GrantingTestAuthorizer: NotificationAuthorizerProtocol {
    private(set) var requests = 0

    func currentStatus() async -> NotificationPermissionStatus { requests == 0 ? .notDetermined : .authorized }

    func requestAuthorization() async -> NotificationAuthorizationOutcome {
        requests += 1
        return .granted
    }

    func requestProvisionalAuthorization() async -> NotificationAuthorizationOutcome { .denied }
}
