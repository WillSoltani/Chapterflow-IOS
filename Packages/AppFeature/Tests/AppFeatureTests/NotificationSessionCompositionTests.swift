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

        // A review session in the same visit moves the deck: the next due card
        // is re-read on the same trigger.
        let due = harness.now.addingTimeInterval(3 * 86_400)
        harness.sources.setCards(.success([reviewCard("r1", dueAt: due)]))
        harness.owner.settingsModel.update { $0.reviewReminderEnabled = true }
        harness.background.fire()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.reviewDue) })
        await harness.owner.invalidate()
    }

    private func reviewCard(_ id: String, dueAt: Date) -> FsrsCard {
        FsrsCard(
            cardId: id, bookId: "book-a", chapterId: nil, front: "Q", back: "A",
            dueAt: ISO8601DateFormatter().string(from: dueAt), stability: 3, difficulty: 5, state: .due,
            lastReviewAt: nil, reps: 1, lapses: 0, elapsedDays: 1, scheduledDays: 3, retrievability: 0.9
        )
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

    @Test("the review reminder reads the whole deck and fires when its next card falls due")
    func reviewReminderFollowsTheServersDeck() async throws {
        // Deployed me/reviews/route.ts:33-47 (mode=all, no limit/cursor):
        // {"cards":[...]} with every card and its dueAt, plus retrievability.
        // One card is already due (fsrs.ts:236-238), one falls due in two days.
        let now = NotificationOwnerHarness.morning()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let overdue = iso.string(from: now.addingTimeInterval(-86_400))
        let next = iso.string(from: now.addingTimeInterval(2 * 86_400))
        func card(_ id: String, _ due: String) -> String {
            #"{"userId":"u1","cardId":"\#(id)","bookId":"book-a","chapterNumber":1,"stability":3.1,"difficulty":5.2,"#
                + #""elapsedDays":2,"scheduledDays":3,"reps":2,"lapses":0,"state":"review","dueAt":"\#(due)","#
                + #""lastReviewAt":"2026-01-01T00:00:00.000Z","front":"Q","back":"A","createdAt":"2026-01-01T00:00:00.000Z","#
                + #""updatedAt":"2026-01-01T00:00:00.000Z","retrievability":0.82}"#
        }
        let client = ReviewDeckWireClient(body: Data(#"{"cards":[\#(card("c-due", overdue)),\#(card("c-next", next))]}"#.utf8))
        let live = SessionReminderSources.live(
            engagement: EngagementRepository(apiClient: client), client: client,
            commitments: CommitmentRepository(apiClient: client)
        )

        let cards = try await live.reviewCards()
        #expect(client.sent == ["/book/me/reviews?mode=all"], "the due-now page can never name the next due card")
        #expect(cards.map(\.cardId) == ["c-due", "c-next"])

        let harness = NotificationOwnerHarness(preferences: NotificationPreferences(reviewReminderEnabled: true), now: now)
        harness.sources.setCards(.success(cards))
        harness.owner.activate()
        #expect(await stackEventually { harness.center.hasPending(id: LocalNotificationID.reviewDue) })
        let request = try #require(
            await harness.center.pendingRequests().first { $0.identifier == LocalNotificationID.reviewDue }
        )
        let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
        let fires = try #require(Calendar.current.date(from: trigger.dateComponents))
        #expect(Calendar.current.isDate(fires, inSameDayAs: now.addingTimeInterval(2 * 86_400)))
        await harness.owner.invalidate()
    }

    @Test("the system triggers relay the app's foreground, background and commitment notifications")
    func systemTriggersRelayTheirNotifications() async throws {
        let center = NotificationCenter()
        let triggers = SessionNotificationTriggers.posted(on: center)
        // Each stream is opened only for its own name's posts, so a stream that
        // listened to another name cannot be satisfied by that name's posts.
        let streams: [(Notification.Name, @MainActor @Sendable () -> AsyncStream<Void>)] = [
            (SessionNotificationTriggers.foregroundName, triggers.foreground),
            (SessionNotificationTriggers.backgroundName, triggers.background),
            (CommitmentRepository.didChangeNotification, triggers.commitmentsChanged),
        ]
        #expect(SessionNotificationTriggers.foregroundName.rawValue == "UIApplicationWillEnterForegroundNotification")
        #expect(SessionNotificationTriggers.backgroundName.rawValue == "UIApplicationDidEnterBackgroundNotification")
        for (name, open) in streams {
            let stream = open()
            let heard = OSAllocatedUnfairLock(initialState: false)
            let listener = Task { @MainActor in
                for await _ in stream {
                    heard.withLock { $0 = true }
                    break
                }
            }
            // Post until the relay's observer is attached and hears one (bounded: 5 s).
            var relayed = false
            for _ in 0..<1_000 where !relayed {
                center.post(name: name, object: nil)
                try? await Task.sleep(for: .milliseconds(5))
                relayed = heard.withLock { $0 }
            }
            listener.cancel()
            #expect(relayed, "\(name.rawValue) was not relayed")
        }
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
