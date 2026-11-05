import CoreKit
import EngagementFeature
import Foundation
import Models
@testable import NotificationsFeature
import os
import Testing
@preconcurrency import UserNotifications
@testable import AppFeature

// MARK: - Every exit leaves an acknowledged removal or a retained claim (CL-037)

/// Invariants 10, 11 and 11a at the production account graph: the scope is
/// built by `DefaultSessionScopeFactory` (`makeProductionSessionScope`), so the
/// teardown under test is `SessionPrivateGraph`'s own. Each test names the
/// `SessionCoordinator` path whose scope calls it reproduces:
///
/// - authoritative signed-out (session expiry; `ReauthView`'s "Sign In Again"
///   → `SessionManager.stepUpCancelled`) and the deleted-account end:
///   `invalidate()` only (`tearDownForAuthoritativeSignedOut`,
///   `endDeletedAccountSession`);
/// - explicit sign-out: `quiesce()` then `invalidate()`
///   (`performSignOutTransaction`);
/// - account switch: the old scope's `invalidate()`, then the new account's
///   scope (`prepareScope(for:generation:)`).
///
/// On the host the graph's notification authorizer is denied, so a scope never
/// registers a token; a test seeds the acknowledged token an earlier launch
/// would have stored.
@Suite("Notification session composition", .serialized)
@MainActor
struct NotificationSessionCompositionTests {

    @Test("invalidate retains the claim and sends no request")
    func invalidateRetainsTheClaimAndSendsNoRequest() async throws {
        let (scope, recorder) = try await makeRecordedProductionScope(subject: "notify-invalidate")
        let namespace = scope.context.storageNamespace
        defer { ProductionAPNsStore.clear(namespace: namespace) }
        ProductionAPNsStore.seedAcknowledgedToken("aa11", namespace: namespace)

        await scope.invalidate()

        #expect(ProductionAPNsStore.removalClaim(namespace: namespace) == "aa11")
        #expect(recorder.all.isEmpty, "invalidate() sent \(recorder.all)")

        // The transport cannot see an attempt the graph's closed teardown permit
        // refuses, so the owner's own teardown is also run over a repository
        // that records every unregister ATTEMPT: invalidate() must make none.
        // Like the scope above, the teardown runs on a session that never
        // activated, so no permission check of activation's own unregisters.
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(), authorized: false)
        harness.seedAcknowledgedToken("aa12")
        await harness.owner.invalidate()
        #expect(harness.devices.unregisterAttempts.isEmpty, "invalidate() attempted \(harness.devices.unregisterAttempts)")
        #expect(harness.removalClaim == "aa12")
    }

    @Test("authoritative signed-out teardown retains the APNs removal claim")
    func authoritativeSignedOutTeardownRetainsTheClaim() async throws {
        let (scope, recorder) = try await makeRecordedProductionScope(subject: "notify-authoritative")
        let namespace = scope.context.storageNamespace
        defer { ProductionAPNsStore.clear(namespace: namespace) }
        await scope.activate()
        await scope.graph?.apnsManager.waitForPendingOperations()
        // The session was live and its device row acknowledged.
        ProductionAPNsStore.seedAcknowledgedToken("bb22", namespace: namespace)

        // Session expiry, "Sign In Again" and the deleted-account end all reach
        // the graph as `invalidate()` with no `quiesce()` before it.
        await scope.invalidate()

        #expect(ProductionAPNsStore.removalClaim(namespace: namespace) == "bb22")
        #expect(recorder.count(containing: "/devices/unregister") == 0)
    }

    @Test("explicit sign-out with a failed unregister keeps its claim")
    func explicitSignOutWithFailedUnregisterKeepsItsClaim() async throws {
        let (scope, recorder) = try await makeRecordedProductionScope(
            subject: "notify-signout", unregisterStatus: 500
        )
        let namespace = scope.context.storageNamespace
        defer { ProductionAPNsStore.clear(namespace: namespace) }
        await scope.activate()
        await scope.graph?.apnsManager.waitForPendingOperations()
        ProductionAPNsStore.seedAcknowledgedToken("cc33", namespace: namespace)

        await scope.quiesce()
        #expect(recorder.count(containing: "/devices/unregister") == 1, "quiesce() is the one place that may unregister")
        #expect(ProductionAPNsStore.removalClaim(namespace: namespace) == "cc33")

        await scope.invalidate()
        #expect(ProductionAPNsStore.removalClaim(namespace: namespace) == "cc33")
        #expect(recorder.count(containing: "/devices/unregister") == 1, "invalidate() sent an unregister")
    }

    @Test("explicit sign-out with an acknowledged unregister leaves no claim")
    func explicitSignOutWithAcknowledgedUnregisterLeavesNoClaim() async throws {
        let (scope, recorder) = try await makeRecordedProductionScope(subject: "notify-signout-ok")
        let namespace = scope.context.storageNamespace
        defer { ProductionAPNsStore.clear(namespace: namespace) }
        await scope.activate()
        await scope.graph?.apnsManager.waitForPendingOperations()
        ProductionAPNsStore.seedAcknowledgedToken("dd44", namespace: namespace)

        await scope.quiesce()
        await scope.invalidate()

        #expect(recorder.count(containing: "/devices/unregister") == 1)
        #expect(ProductionAPNsStore.removalClaim(namespace: namespace) == nil)
    }

    @Test("an account switch keeps A's claim through B's whole session")
    func accountSwitchKeepsTheFirstAccountsClaim() async throws {
        let (scopeA, recorderA) = try await makeRecordedProductionScope(subject: "notify-switch-a")
        let namespaceA = scopeA.context.storageNamespace
        defer { ProductionAPNsStore.clear(namespace: namespaceA) }
        await scopeA.activate()
        await scopeA.graph?.apnsManager.waitForPendingOperations()
        ProductionAPNsStore.seedAcknowledgedToken("ee55", namespace: namespaceA)
        // `prepareScope` replacing A invalidates the old scope.
        await scopeA.invalidate()
        #expect(ProductionAPNsStore.removalClaim(namespace: namespaceA) == "ee55")

        let (scopeB, recorderB) = try await makeRecordedProductionScope(subject: "notify-switch-b")
        let namespaceB = scopeB.context.storageNamespace
        defer { ProductionAPNsStore.clear(namespace: namespaceB) }
        #expect(namespaceB != namespaceA)
        await scopeB.activate()
        await scopeB.graph?.apnsManager.waitForPendingOperations()
        await scopeB.quiesce()
        await scopeB.invalidate()

        // B never read, sent or cleared A's claim.
        #expect(ProductionAPNsStore.removalClaim(namespace: namespaceA) == "ee55")
        #expect(ProductionAPNsStore.removalClaim(namespace: namespaceB) == nil)
        #expect(recorderA.count(containing: "/devices/unregister") == 0)
        #expect(recorderB.count(containing: "/devices/unregister") == 0)
    }
}

// MARK: - The one local-reminder owner (CL-041, V0-08, CL-040; invariants 8, 14-17, 19)

extension NotificationSessionCompositionTests {

    private func idle(_ harness: NotificationOwnerHarness) async {
        await harness.owner.waitUntilIdle()
    }

    @Test("an active session reschedules from confirmed inputs on activate, foreground and a preference change")
    func reschedulesOnEveryTrigger() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(
            readingReminderEnabled: true, reminderTimeLocal: "21:00", streakReminderEnabled: true
        ))
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: harness.now)!
        harness.sources.setStreak(
            current: 4, lastActivityDate: NotificationOwnerHarness.dayKey(yesterday), answeredAt: harness.now
        )
        let followUp = harness.now.addingTimeInterval(2 * 86_400)
        harness.sources.setCommitments(.success([NotificationOwnerHarness.commitment("c1", followUp: followUp)]))

        // Activation: every kind derived from what the server confirmed.
        harness.owner.activate()
        #expect(await stackEventually {
            harness.center.pendingIdentifiers.isSuperset(of: [
                LocalNotificationID.dailyReading, LocalNotificationID.streakAtRisk,
                LocalNotificationID.commitment("c1"),
            ])
        })

        // Foreground: the server now confirms a reading today, so tonight's
        // warning is withdrawn.
        harness.sources.setStreak(
            current: 5, lastActivityDate: NotificationOwnerHarness.dayKey(harness.now), answeredAt: harness.now
        )
        harness.foreground.fire()
        #expect(await stackEventually { !harness.center.hasPending(id: LocalNotificationID.streakAtRisk) })

        // A commitment change re-reads the list.
        harness.sources.setCommitments(.success([]))
        harness.commitmentsChanged.fire()
        #expect(await stackEventually { !harness.center.hasPending(id: LocalNotificationID.commitment("c1")) })

        // A preference change.
        harness.owner.settingsModel.update { $0.readingReminderEnabled = false }
        #expect(await stackEventually { !harness.center.hasPending(id: LocalNotificationID.dailyReading) })

        await harness.owner.invalidate()
    }

    @Test("an input that failed to load leaves that kind untouched")
    func failedInputLeavesItsKindUntouched() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(
            readingReminderEnabled: true, streakReminderEnabled: true
        ))
        try await harness.seedPending(LocalNotificationID.streakAtRisk)
        try await harness.seedPending(LocalNotificationID.commitment("old"))
        harness.sources.failStreak()
        harness.sources.setCommitments(.failure(.offline))

        harness.owner.activate()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.dailyReading) })
        await idle(harness)

        let removed = Set(harness.center.removedIdentifierBatches.flatMap { $0 })
        #expect(harness.center.hasPending(id: LocalNotificationID.streakAtRisk))
        #expect(harness.center.hasPending(id: LocalNotificationID.commitment("old")))
        #expect(!removed.contains(LocalNotificationID.streakAtRisk))
        #expect(!removed.contains(LocalNotificationID.commitment("old")))
        await harness.owner.invalidate()
    }

    @Test("streak-at-risk follows only a streak the server confirmed today")
    func streakAtRiskFollowsTheConfirmedStreak() async throws {
        let prefs = NotificationPreferences(streakReminderEnabled: true)
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: NotificationOwnerHarness.morning())!
        let lastRead = NotificationOwnerHarness.dayKey(yesterday)

        // A confirmed live streak, not read today: warned.
        let live = NotificationOwnerHarness(preferences: prefs)
        live.sources.setStreak(current: 3, lastActivityDate: lastRead, answeredAt: live.now)
        live.owner.activate()
        #expect(await stackEventually { live.center.hasPending(id: LocalNotificationID.streakAtRisk) })
        await live.owner.invalidate()

        // The server confirms no streak: nothing to lose, nothing claimed.
        let none = NotificationOwnerHarness(preferences: prefs)
        try await none.seedPending(LocalNotificationID.streakAtRisk)
        none.sources.setStreak(current: 0, lastActivityDate: lastRead, answeredAt: none.now)
        none.owner.activate()
        #expect(await stackEventually { !none.center.hasPending(id: LocalNotificationID.streakAtRisk) })
        await none.owner.invalidate()

        // An answer from an earlier day says nothing about tonight, and neither
        // does a cached copy the refresh fell back to: untouched, neither
        // removed nor added again.
        let stale = NotificationOwnerHarness(preferences: prefs)
        stale.sources.setStreak(current: 9, lastActivityDate: lastRead, answeredAt: yesterday)
        let cached = NotificationOwnerHarness(preferences: prefs)
        cached.sources.setCachedStreak(current: 9, lastActivityDate: lastRead, storedAt: cached.now)
        for harness in [stale, cached] {
            try await harness.seedPending(LocalNotificationID.streakAtRisk)
            harness.owner.activate()
            await idle(harness)
            #expect(harness.owner.completedPasses > 0)
            #expect(harness.center.hasPending(id: LocalNotificationID.streakAtRisk))
            #expect(!harness.center.removedIdentifierBatches.flatMap { $0 }.contains(LocalNotificationID.streakAtRisk))
            let adds = harness.center.addedRequests.filter { $0.identifier == LocalNotificationID.streakAtRisk }
            #expect(adds.count == 1, "only the seeded request: the owner added a streak warning from an unconfirmed answer")
            await harness.owner.invalidate()
        }
    }

    @Test("a reading confirmed today withdraws the streak warning when the app moves to the background")
    func backgroundWithdrawsTheStreakWarning() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(streakReminderEnabled: true))
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: harness.now)!
        harness.sources.setStreak(
            current: 4, lastActivityDate: NotificationOwnerHarness.dayKey(yesterday), answeredAt: harness.now
        )
        harness.owner.activate()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.streakAtRisk) })

        // The user reads, then leaves the app without coming back: no foreground.
        harness.sources.setStreak(
            current: 5, lastActivityDate: NotificationOwnerHarness.dayKey(harness.now), answeredAt: harness.now
        )
        harness.background.fire()
        #expect(await stackEventually { !harness.center.hasPending(id: LocalNotificationID.streakAtRisk) })

        // Cards that fell due during the visit are re-read on the same trigger.
        harness.sources.setDueReviews(2)
        harness.owner.settingsModel.update { $0.reviewReminderEnabled = true }
        harness.background.fire()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.reviewDue) })
        await harness.owner.invalidate()
    }

    @Test("a streak warning firing in the foreground after the server confirmed today's reading is not shown, and is withdrawn")
    func foregroundPresentationRechecksTheStreak() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(streakReminderEnabled: true))
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: harness.now)!
        harness.sources.setStreak(
            current: 4, lastActivityDate: NotificationOwnerHarness.dayKey(yesterday), answeredAt: harness.now
        )
        harness.owner.activate()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.streakAtRisk) })
        #expect(harness.presentation.hasSessionCheck, "activation installed no presentation check")
        let snoozedWarning = NotificationSnoozePolicy.identifier(snoozing: LocalNotificationID.streakAtRisk)

        // Unconfirmed, or unknown: the warning still stands, so it is shown.
        #expect(await harness.presentation.shouldPresent(LocalNotificationID.streakAtRisk))
        harness.sources.failStreak()
        #expect(await harness.presentation.shouldPresent(LocalNotificationID.streakAtRisk), "an unknown streak hid the warning")
        #expect(harness.center.hasPending(id: LocalNotificationID.streakAtRisk))

        // The reader finishes a chapter and stays in the app: no foreground or
        // background event. At 20:00 the warning fires in the foreground.
        harness.sources.setStreak(
            current: 5, lastActivityDate: NotificationOwnerHarness.dayKey(harness.now), answeredAt: harness.now
        )
        #expect(await harness.presentation.shouldPresent(LocalNotificationID.dailyReading), "another kind was hidden")
        #expect(await !harness.presentation.shouldPresent(snoozedWarning), "a contradicted snoozed warning was shown")
        #expect(await !harness.presentation.shouldPresent(LocalNotificationID.streakAtRisk), "a contradicted warning was shown")
        #expect(await stackEventually { !harness.center.hasPending(id: LocalNotificationID.streakAtRisk) })

        await harness.owner.invalidate()
        #expect(!harness.presentation.hasSessionCheck, "an ended session still decides what is shown")
        #expect(await harness.presentation.shouldPresent(LocalNotificationID.streakAtRisk))
    }

    @Test("the review reminder fires a while after a pass that finds cards due; none withdraws it; unknown leaves it")
    func reviewReminderFollowsTheServersDueTotal() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(reviewReminderEnabled: true))
        harness.sources.setDueReviews(3)
        harness.owner.activate()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.reviewDue) })
        let request = try #require(
            await harness.center.pendingRequests().first { $0.identifier == LocalNotificationID.reviewDue }
        )
        #expect(request.content.body == "3 cards due for review.")
        let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
        let fires = try #require(Calendar.current.date(from: trigger.dateComponents))
        #expect(fires == harness.now.addingTimeInterval(LocalNotificationScheduler.reviewsWaitingDelay))

        // The due total could not be read: the reminder is left as it was.
        harness.sources.setDueReviews(nil)
        harness.background.fire()
        await idle(harness)
        #expect(harness.center.hasPending(id: LocalNotificationID.reviewDue), "an unknown total withdrew the reminder")

        // The reader cleared the deck: the server says none is due.
        harness.sources.setDueReviews(0)
        harness.background.fire()
        #expect(await stackEventually { !harness.center.hasPending(id: LocalNotificationID.reviewDue) })
        await harness.owner.invalidate()
    }

    @Test("session end removes pending and delivered local requests, including commitment_followup_ ids and snoozed copies")
    func sessionEndRemovesEveryLocalRequest() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(), authorized: false)
        let snoozed = NotificationSnoozePolicy.identifier(snoozing: LocalNotificationID.dailyReading)
        for identifier in [LocalNotificationID.dailyReading, snoozed, "commitment_followup_c9",
                           "review-due-1700000000", "elsewhere.not-ours"] {
            try await harness.seedPending(identifier)
        }
        for identifier in [LocalNotificationID.streakAtRisk, "commitment_followup_c8", "review-due-1", "server-push-1"] {
            harness.center.markDelivered(identifier)
        }
        harness.owner.activate()
        await idle(harness)

        await harness.owner.invalidate()

        #expect(harness.center.pendingIdentifiers == ["elsewhere.not-ours"])
        #expect(harness.center.deliveredIdentifierSet == ["server-push-1"])
    }

    @Test("without notification permission nothing is scheduled")
    func nothingIsScheduledWithoutPermission() async throws {
        let harness = NotificationOwnerHarness(
            preferences: NotificationPreferences(readingReminderEnabled: true, streakReminderEnabled: true),
            authorized: false
        )
        harness.sources.setStreak(current: 2, lastActivityDate: nil, answeredAt: harness.now)
        harness.owner.activate()
        await idle(harness)
        #expect(harness.owner.completedPasses > 0)
        #expect(harness.center.addedRequests.isEmpty)
        await harness.owner.invalidate()
    }

    @Test("the onboarding reminder answer reschedules the daily reminder")
    func onboardingAnswerReschedules() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(readingReminderEnabled: false))
        harness.owner.activate()
        await idle(harness)
        #expect(!harness.center.hasPending(id: LocalNotificationID.dailyReading))

        await OnboardingReminderBridge(settings: harness.owner.settingsModel)
            .applyOnboardingReminder(hour: 7, minute: 30, enabled: true)

        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.dailyReading) })
        let request = try #require(
            await harness.center.pendingRequests().first { $0.identifier == LocalNotificationID.dailyReading }
        )
        let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
        #expect(trigger.dateComponents.hour == 7)
        #expect(trigger.dateComponents.minute == 30)
        await harness.owner.invalidate()
    }

    @Test("an onboarding reminder answer given while the preferences failed to load is sent and scheduled after the next load")
    func onboardingAnswerSurvivesAFailedLoad() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(readingReminderEnabled: false))
        harness.preferences.fetchError = .offline
        harness.owner.activate()
        await idle(harness)
        #expect(harness.owner.settingsModel.preferences == nil)

        await OnboardingReminderBridge(settings: harness.owner.settingsModel)
            .applyOnboardingReminder(hour: 7, minute: 30, enabled: true)
        await idle(harness)
        #expect(harness.preferences.saveAttempts == 0, "a PATCH was sent before the server's values loaded")
        #expect(!harness.center.hasPending(id: LocalNotificationID.dailyReading))

        // The server answers on the next foreground: the answer is laid over its
        // values, sent, and scheduled.
        harness.preferences.fetchError = nil
        harness.foreground.fire()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.dailyReading) })
        await harness.owner.settingsModel.waitForPendingSave()
        let sent = try #require(harness.preferences.savedPatches.last, "the answer was dropped")
        #expect(sent.reminderTimeLocal == "07:30")
        #expect(sent.readingReminderEnabled == true)
        #expect(harness.owner.settingsModel.syncState == .synced)
        let request = try #require(
            await harness.center.pendingRequests().first { $0.identifier == LocalNotificationID.dailyReading }
        )
        let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
        #expect(trigger.dateComponents.hour == 7)
        #expect(trigger.dateComponents.minute == 30)
        await harness.owner.invalidate()
    }

    @Test("foreground re-sends a retained preference change through the model")
    func foregroundResendsTheRetainedChange() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(streakReminderEnabled: true))
        harness.owner.activate()
        await idle(harness)
        #expect(harness.owner.settingsModel.preferences != nil)

        harness.preferences.saveError = .offline
        harness.owner.settingsModel.update { $0.streakReminderEnabled = false }
        await harness.owner.settingsModel.waitForPendingSave()
        #expect(harness.owner.settingsModel.hasUnsyncedChanges)
        #expect(harness.preferences.savedPatches.isEmpty)

        harness.preferences.saveError = nil
        harness.foreground.fire()
        #expect(await stackEventually { harness.preferences.savedPatches.count == 1 })
        await harness.owner.settingsModel.waitForPendingSave()
        #expect(!harness.owner.settingsModel.hasUnsyncedChanges)
        await harness.owner.invalidate()
    }

    @Test("Snooze is installed while the session is active and adds one cf.local request that opens nothing")
    func snoozeIsWiredForTheActiveSessionOnly() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences())
        let responder = harness.snooze
        #expect(!responder.hasSessionHandler)

        harness.owner.activate()
        #expect(responder.hasSessionHandler, "activation installed no Snooze handler")
        let content = UNMutableNotificationContent()
        content.title = "Time to read"
        var routed: [URL] = []
        let outcome = await PushResponseDispatch.respond(
            actionIdentifier: PushActionIdentifier.snooze, content: content,
            requestIdentifier: LocalNotificationID.dailyReading, route: { routed.append($0) }, responder: responder
        )
        #expect(outcome == .snoozed)
        #expect(routed.isEmpty, "Snooze opened \(routed)")
        let snoozed = NotificationSnoozePolicy.identifier(snoozing: LocalNotificationID.dailyReading)
        #expect(harness.center.addedRequests.filter { $0.identifier == snoozed }.count == 1)
        #expect(harness.center.hasPending(id: snoozed))

        await harness.owner.quiesce()
        #expect(!responder.hasSessionHandler, "a quiesced session still snoozes")
        #expect(!responder.canRespond, "a quiesced session left its record: a cold-launch tap would schedule")
        harness.owner.resume()
        #expect(responder.hasSessionHandler)
        await harness.owner.invalidate()
        #expect(!responder.hasSessionHandler, "an ended session still snoozes")
        #expect(!responder.canRespond, "an ended session left its record: a tap would schedule under no account")
    }

    @Test("the session's Snooze moves the copy out of the account's quiet hours")
    func sessionSnoozeHonoursTheAccountsQuietHours() async throws {
        // 10:00; the proposal is 20:00 (NotificationCoordinator.snoozeFireDate),
        // inside the account's 19:00-21:30 window.
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(
            quietHoursEnabled: true, quietHoursStart: "19:00", quietHoursEnd: "21:30"
        ))
        harness.owner.activate()
        await idle(harness)
        #expect(harness.owner.settingsModel.preferences?.quietHoursInForce == true)

        let outcome = await harness.snooze.respond(to: UNMutableNotificationContent(), identifier: "apns-7")
        #expect(outcome == .handledBySession)
        let request = try #require(harness.center.addedRequests.first { $0.identifier == "cf.local.snooze.apns-7" })
        let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
        let fires = try #require(Calendar.current.date(from: trigger.dateComponents))
        let windowEnd = try #require(Calendar.current.date(bySettingHour: 21, minute: 30, second: 0, of: harness.now))
        #expect(fires == windowEnd, "the session snoozed into its own quiet hours: \(fires)")
        await harness.owner.invalidate()
    }

    @Test("a Snooze that launches the app before any session starts still adds one copy, outside the recorded quiet hours")
    func snoozeWithoutARunningSessionUsesTheRecord() async throws {
        let defaults = try #require(UserDefaults(suiteName: "cf-notify-snooze-\(UUID().uuidString)"))
        let center = SpyNotificationCenter()
        let harness = NotificationOwnerHarness(
            preferences: NotificationPreferences(quietHoursEnabled: true, quietHoursStart: "19:00", quietHoursEnd: "21:30"),
            snooze: makeTestSnoozeResponder(center: center, defaults: defaults)
        )
        harness.owner.activate()
        await idle(harness)

        // The process ends with the session live; the tap relaunches it in the
        // background, where no session has started: a fresh responder, no handler.
        let relaunched = makeTestSnoozeResponder(center: center, defaults: defaults)
        #expect(!relaunched.hasSessionHandler)
        let outcome = await PushResponseDispatch.respond(
            actionIdentifier: PushActionIdentifier.snooze, content: UNMutableNotificationContent(),
            requestIdentifier: "apns-8", route: nil, responder: relaunched
        )
        #expect(outcome == .snoozed)
        let copies = center.addedRequests.filter { $0.identifier == "cf.local.snooze.apns-8" }
        #expect(copies.count == 1)
        let trigger = try #require(copies.first?.trigger as? UNCalendarNotificationTrigger)
        let fires = try #require(Calendar.current.date(from: trigger.dateComponents))
        let windowEnd = try #require(Calendar.current.date(bySettingHour: 21, minute: 30, second: 0, of: harness.now))
        #expect(fires == windowEnd)

        // Once the session has ended there is no account to snooze under.
        await harness.owner.invalidate()
        let afterEnd = makeTestSnoozeResponder(center: center, defaults: defaults)
        let ended = await PushResponseDispatch.respond(
            actionIdentifier: PushActionIdentifier.snooze, content: UNMutableNotificationContent(),
            requestIdentifier: "apns-9", route: nil, responder: afterEnd
        )
        #expect(ended == .snoozeUnhandled)
        #expect(!center.addedRequests.contains { $0.identifier == "cf.local.snooze.apns-9" })
    }

    @Test("a session that ends after the next one installed Snooze removes nothing")
    func lateTeardownLeavesTheNextSessionsSnooze() async throws {
        let responder = makeTestSnoozeResponder()
        let first = NotificationOwnerHarness(preferences: NotificationPreferences(), snooze: responder)
        let second = NotificationOwnerHarness(preferences: NotificationPreferences(), snooze: responder)
        first.owner.activate()
        second.owner.activate()
        await first.owner.invalidate()
        #expect(responder.hasSessionHandler)
        #expect(responder.canRespond, "the first account's teardown cleared the second account's record")
        await second.owner.invalidate()
        #expect(!responder.hasSessionHandler)
    }

    @Test("a session that ends after the next one activated leaves the next one's foreground check")
    func lateTeardownLeavesTheNextSessionsPresentationCheck() async throws {
        let gate = NotificationPresentationGate()
        let prefs = NotificationPreferences(streakReminderEnabled: true)
        let first = NotificationOwnerHarness(preferences: prefs, presentation: gate)
        let second = NotificationOwnerHarness(preferences: prefs, presentation: gate)
        // The second account read today: its streak warning is contradicted.
        second.sources.setStreak(
            current: 5, lastActivityDate: NotificationOwnerHarness.dayKey(second.now), answeredAt: second.now
        )
        first.owner.activate()
        second.owner.activate()
        await first.owner.invalidate()
        #expect(gate.hasSessionCheck, "the first account's late teardown cleared the second account's check")
        #expect(await !gate.shouldPresent(LocalNotificationID.streakAtRisk), "the second account's check no longer decides")
        await second.owner.invalidate()
        #expect(!gate.hasSessionCheck)
    }
}

// MARK: - Badge at session end (CL-039, invariant 13)

/// The session-end half of red-team L. The fetch-driven half lives in
/// `NotificationsFeatureTests.NotificationBadgeTests`.
@Suite("App icon badge — session end")
@MainActor
struct NotificationBadgeTests {

    @Test("quiesce and invalidate set the badge to 0")
    func quiesceAndInvalidateZeroTheBadge() async throws {
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(), authorized: false)
        harness.inbox.stubbedUnreadCount = 5
        harness.owner.activate()
        await harness.owner.inboxModel.fetch()
        #expect(await harness.badge.writes == [5])

        await harness.owner.quiesce()
        #expect(await harness.badge.writes == [5, 0])

        harness.owner.resume()
        await harness.owner.inboxModel.fetch()
        #expect(await harness.badge.writes == [5, 0, 5])

        await harness.owner.invalidate()
        #expect(await harness.badge.writes.last == 0)
        #expect(harness.owner.inboxModel.unreadCount == 0)
    }
}
