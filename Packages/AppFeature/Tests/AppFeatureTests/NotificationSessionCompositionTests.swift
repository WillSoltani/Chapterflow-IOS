import CoreKit
import Foundation
import Models
@testable import NotificationsFeature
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

        // An answer from an earlier day says nothing about tonight: untouched.
        let stale = NotificationOwnerHarness(preferences: prefs)
        try await stale.seedPending(LocalNotificationID.streakAtRisk)
        stale.sources.setStreak(current: 9, lastActivityDate: lastRead, answeredAt: yesterday)
        stale.owner.activate()
        await idle(stale)
        #expect(stale.owner.completedPasses > 0)
        #expect(stale.center.hasPending(id: LocalNotificationID.streakAtRisk))
        #expect(!stale.center.removedIdentifierBatches.flatMap { $0 }.contains(LocalNotificationID.streakAtRisk))
        await stale.owner.invalidate()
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
        let slot = RecordingSnoozeSlot()
        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(), snooze: slot)
        #expect(slot.handler == nil)

        harness.owner.activate()
        let handler = try #require(slot.handler, "activation installed no Snooze handler")
        let content = UNMutableNotificationContent()
        content.title = "Time to read"
        await handler(content, LocalNotificationID.dailyReading)
        let snoozed = NotificationSnoozePolicy.identifier(snoozing: LocalNotificationID.dailyReading)
        #expect(harness.center.addedRequests.filter { $0.identifier == snoozed }.count == 1)
        #expect(harness.center.hasPending(id: snoozed))

        await harness.owner.quiesce()
        #expect(slot.handler == nil, "a quiesced session still snoozes")
        harness.owner.resume()
        #expect(slot.handler != nil)
        await harness.owner.invalidate()
        #expect(slot.handler == nil, "an ended session still snoozes")
    }

    @Test("a session that ends after the next one installed Snooze removes nothing")
    func lateTeardownLeavesTheNextSessionsSnooze() async throws {
        let slot = RecordingSnoozeSlot()
        let first = NotificationOwnerHarness(preferences: NotificationPreferences(), snooze: slot)
        let second = NotificationOwnerHarness(preferences: NotificationPreferences(), snooze: slot)
        first.owner.activate()
        second.owner.activate()
        await first.owner.invalidate()
        #expect(slot.handler != nil)
        await second.owner.invalidate()
        #expect(slot.handler == nil)
    }

    @Test("AppDelegate hands its completion to the bridge instead of calling it first")
    func appDelegateCompletionWaitsForTheBridge() throws {
        let source = try QuickActionSources.text(atSourcePath: "AppDelegate.swift")
        let body = try #require(source.components(separatedBy: "didReceive response: UNNotificationResponse").last)
        let method = try #require(body.components(separatedBy: "\n    }\n").first)
        let respond = try #require(method.range(of: "await PushRoutingBridge.shared.respond(to: response)"),
                                   "the delegate does not wait for the bridge")
        let completion = try #require(method.range(of: "completionHandler()"), "the completion is never called")
        #expect(respond.upperBound <= completion.lowerBound, "the completion is called before the snooze add settles")
        #expect(method.components(separatedBy: "completionHandler()").count == 2, "the completion is called twice")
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
