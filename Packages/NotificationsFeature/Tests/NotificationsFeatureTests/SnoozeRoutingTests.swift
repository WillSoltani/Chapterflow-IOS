import Foundation
import Testing
@preconcurrency import UserNotifications
@testable import NotificationsFeature

/// CL-040 (OD-14, invariant 19), the platform-neutral half: what a Snooze tap
/// schedules, that it opens nothing, and that the delegate's completion waits
/// for the add to settle (bounded), and who answers the tap
/// (``NotificationSnoozeResponder``: the active session's owner, or the
/// no-session fallback, or nobody when no account session is live).
@Suite("Snooze routing")
@MainActor
struct SnoozeRoutingTests {

    private static var calendar: Calendar { .current }

    private static func date(day: Int = 2, hour: Int, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour, minute: minute)) ?? .distantPast
    }

    private static func fireDate(of request: UNNotificationRequest) -> Date? {
        (request.trigger as? UNCalendarNotificationTrigger).flatMap { calendar.date(from: $0.dateComponents) }
    }

    private static func pushContent() -> UNMutableNotificationContent {
        // A delivered server push: buildApnsPayload, push-payload-core.ts:321-339.
        let content = UNMutableNotificationContent()
        content.title = "Time to read"
        content.body = "Your daily reminder"
        content.categoryIdentifier = PushCategoryIdentifier.readingReminder
        content.threadIdentifier = "reminders"
        content.badge = 3
        content.userInfo = ["type": "reading_reminder", "route": "chapterflow://home"]
        return content
    }

    private static let quietEvening = NotificationPreferences(
        quietHoursEnabled: true, quietHoursStart: "19:00", quietHoursEnd: "21:30"
    )

    @Test("Snooze adds one cf.local request at snoozeFireDate outside quiet hours and routes nowhere")
    func snoozeAddsOneRequestOutsideQuietHoursAndRoutesNowhere() async throws {
        let now = Self.date(hour: 10)
        // snoozeFireDate(10:00) is 20:00 the same evening, inside 19:00-21:30.
        #expect(NotificationCoordinator.snoozeFireDate(from: now, cal: Self.calendar) == Self.date(hour: 20))

        let spy = SpyNotificationCenter()
        let scheduler = LocalNotificationScheduler(center: spy, clock: FixedNotificationClock(now: now))
        var routed: [URL] = []
        let content = Self.pushContent()

        let outcome = await PushResponseDispatch.dispatch(
            actionIdentifier: PushActionIdentifier.snooze,
            userInfo: content.userInfo,
            route: { routed.append($0) },
            snooze: { await scheduler.snooze(content, originalIdentifier: "apns-1", prefs: Self.quietEvening) }
        )

        #expect(outcome == .snoozed)
        #expect(routed.isEmpty, "Snooze opened \(routed)")
        #expect(spy.addedRequests.count == 1)
        let request = try #require(spy.addedRequests.first)
        #expect(request.identifier == "cf.local.snooze.apns-1")
        #expect(request.identifier.hasPrefix("cf.local."), "session end clears only cf.local.* requests")
        #expect(Self.fireDate(of: request) == Self.date(hour: 21, minute: 30), "moved to the end of quiet hours")
        #expect((request.trigger as? UNCalendarNotificationTrigger)?.repeats == false)
    }

    @Test("with quiet hours off, absent or unknown, the snooze fires at snoozeFireDate")
    func snoozeWithoutQuietHoursKeepsTheProposedTime() {
        let now = Self.date(hour: 10)
        let proposed = Self.date(hour: 20)
        let stored = NotificationPreferences(quietHoursEnabled: false, quietHoursStart: "19:00", quietHoursEnd: "21:30")
        let malformed = NotificationPreferences(quietHoursEnabled: true, quietHoursStart: "7pm", quietHoursEnd: "21:30")
        for prefs in [stored, malformed, nil] as [NotificationPreferences?] {
            #expect(NotificationSnoozePolicy.fireDate(now: now, prefs: prefs, calendar: Self.calendar) == proposed)
        }
        // After 18:00 the proposal is two hours on; a midnight-spanning window
        // moves it to the next morning's end.
        let late = Self.date(hour: 22)
        let overnight = NotificationPreferences(quietHoursEnabled: true, quietHoursStart: "23:00", quietHoursEnd: "07:00")
        #expect(
            NotificationSnoozePolicy.fireDate(now: late, prefs: overnight, calendar: Self.calendar)
                == Self.date(day: 3, hour: 7)
        )
    }

    @Test("the snoozed copy keeps the notification's content and drops its badge count and attachments")
    func snoozedCopyContent() {
        let content = Self.pushContent()
        let request = NotificationSnoozePolicy.request(
            snoozing: content, originalIdentifier: "apns-1", now: Self.date(hour: 10), prefs: nil, calendar: Self.calendar
        )
        #expect(request.content.title == content.title)
        #expect(request.content.body == content.body)
        #expect(request.content.categoryIdentifier == PushCategoryIdentifier.readingReminder)
        #expect(request.content.threadIdentifier == content.threadIdentifier)
        #expect(request.content.userInfo["route"] as? String == "chapterflow://home")
        #expect(request.content.badge == nil, "a stale aps.badge must not be re-applied to the icon")
        #expect(request.content.attachments.isEmpty)
    }

    @Test("snoozing the same notification again replaces its copy instead of stacking one")
    func snoozeIsIdempotentPerNotification() async {
        let spy = SpyNotificationCenter()
        let scheduler = LocalNotificationScheduler(center: spy, clock: FixedNotificationClock(now: Self.date(hour: 10)))
        let content = Self.pushContent()
        await scheduler.snooze(content, originalIdentifier: "apns-1", prefs: nil)
        let copy = spy.addedRequests[0]
        await scheduler.snooze(copy.content, originalIdentifier: copy.identifier, prefs: nil)
        await scheduler.snooze(content, originalIdentifier: LocalNotificationID.dailyReading, prefs: nil)
        #expect(spy.pendingIdentifiers == ["cf.local.snooze.apns-1", "cf.local.snooze.daily-reading"])
        await scheduler.cancelAll()
        #expect(spy.pendingIdentifiers.isEmpty, "session end removes snoozed copies")
    }

    @Test("a reminder whose claim stopped being true takes its snoozed copy with it")
    func cancellingAKindRemovesItsSnoozedCopy() async {
        let spy = SpyNotificationCenter()
        let scheduler = LocalNotificationScheduler(center: spy, clock: FixedNotificationClock(now: Self.date(hour: 10)))
        await scheduler.snooze(Self.pushContent(), originalIdentifier: LocalNotificationID.streakAtRisk, prefs: nil)
        #expect(spy.hasPending(id: "cf.local.snooze.streak-at-risk"))
        await scheduler.reschedule(input: LocalSchedulerInput(
            prefs: NotificationPreferences(streakReminderEnabled: true),
            cards: [], commitments: [], readToday: true, confirmedStreak: 4
        ))
        #expect(!spy.hasPending(id: "cf.local.snooze.streak-at-risk"))
    }

    // MARK: - Completion timing (the delegate seam)

    @Test("the delegate completion runs after the snooze add settles", .timeLimit(.minutes(1)))
    func completionWaitsForTheAdd() async {
        let center = GatedSchedulingCenter()
        let scheduler = LocalNotificationScheduler(center: center, clock: FixedNotificationClock(now: Self.date(hour: 10)))
        let content = Self.pushContent()
        let completed = CompletionFlag()

        let dispatch = Task { @MainActor in
            let outcome = await PushResponseDispatch.dispatch(
                actionIdentifier: PushActionIdentifier.snooze,
                userInfo: content.userInfo,
                route: nil,
                snooze: { await scheduler.snooze(content, originalIdentifier: "apns-1", prefs: nil) }
            )
            completed.set()   // where PushRoutingBridge calls the delegate's completion handler
            return outcome
        }

        guard await center.waitForAddToStart() else {
            dispatch.cancel()
            center.releaseAdd()
            Issue.record("the snooze add did not start before the test was cancelled")
            return
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(!completed.isSet, "the completion ran while the add was still in flight")
        #expect(center.added.isEmpty)

        center.releaseAdd()
        let outcome = await dispatch.value
        #expect(outcome == .snoozed)
        #expect(completed.isSet)
        #expect(center.added.count == 1, "the add had settled when the completion ran")
    }

    @Test("a snooze add that never settles releases the completion at the bound")
    func completionIsBounded() async {
        let clockStart = ContinuousClock.now
        let outcome = await PushResponseDispatch.dispatch(
            actionIdentifier: PushActionIdentifier.snooze,
            userInfo: [:],
            route: nil,
            snooze: { try? await Task.sleep(for: .seconds(30)) },
            bound: .milliseconds(100)
        )
        #expect(outcome == .snoozeTimedOut)
        #expect(ContinuousClock.now - clockStart < .seconds(10))
        #expect(PushResponseDispatch.snoozeBound <= .seconds(10))
    }

    @Test("with no snooze handler installed nothing is scheduled and nothing is opened")
    func snoozeWithoutHandler() async {
        var routed: [URL] = []
        let outcome = await PushResponseDispatch.dispatch(
            actionIdentifier: PushActionIdentifier.snooze,
            userInfo: ["type": "reading_reminder"],
            route: { routed.append($0) },
            snooze: nil
        )
        #expect(outcome == .snoozeUnhandled)
        #expect(routed.isEmpty)
    }

    // MARK: - Who answers (NotificationSnoozeResponder)

    private static func responder(
        _ center: SpyNotificationCenter, defaults: UserDefaults? = nil
    ) -> NotificationSnoozeResponder {
        NotificationSnoozeResponder(
            center: center, clock: FixedNotificationClock(now: date(hour: 10)),
            defaults: defaults ?? UserDefaults(suiteName: "test-snooze-\(UUID().uuidString)")!
        )
    }

    @Test("with no account session on this device a Snooze schedules nothing and opens nothing")
    func snoozeWithNoAccountSession() async {
        let spy = SpyNotificationCenter()
        let responder = Self.responder(spy)
        var routed: [URL] = []
        let outcome = await PushResponseDispatch.respond(
            actionIdentifier: PushActionIdentifier.snooze, content: Self.pushContent(),
            requestIdentifier: "apns-1", route: { routed.append($0) }, responder: responder
        )
        #expect(outcome == .snoozeUnhandled)
        #expect(await responder.respond(to: Self.pushContent(), identifier: "apns-1") == .noAccountSession)
        #expect(spy.addedRequests.isEmpty)
        #expect(routed.isEmpty)
    }

    @Test("with no session running a Snooze adds one copy outside the recorded quiet hours")
    func snoozeWithoutRunningSessionUsesTheRecord() async throws {
        let spy = SpyNotificationCenter()
        let responder = Self.responder(spy)
        responder.record(account: "acct-a", preferences: Self.quietEvening)

        let outcome = await PushResponseDispatch.respond(
            actionIdentifier: PushActionIdentifier.snooze, content: Self.pushContent(),
            requestIdentifier: "apns-1", route: nil, responder: responder
        )
        #expect(outcome == .snoozed)
        #expect(spy.addedRequests.map(\.identifier) == ["cf.local.snooze.apns-1"])
        let request = try #require(spy.addedRequests.first)
        #expect(Self.fireDate(of: request) == Self.date(hour: 21, minute: 30), "moved to the end of quiet hours")
        #expect(request.content.badge == nil)

        // Unknown preferences: unknown quiet hours, so the proposed time stands.
        responder.record(account: "acct-a", preferences: nil)
        #expect(await responder.respond(to: Self.pushContent(), identifier: "apns-2") == .scheduledWithoutSession)
        let unknown = try #require(spy.addedRequests.last)
        #expect(Self.fireDate(of: unknown) == Self.date(hour: 20))
    }

    @Test("an installed session handler answers instead of the record, and only its owner removes it")
    func sessionHandlerTakesPrecedence() async {
        let spy = SpyNotificationCenter()
        let responder = Self.responder(spy)
        responder.record(account: "acct-a", preferences: nil)
        let first = UUID()
        let second = UUID()
        let handled = HandledLog()
        responder.install(owner: first) { _, identifier in handled.items.append("first:\(identifier)") }
        responder.install(owner: second) { _, identifier in handled.items.append("second:\(identifier)") }
        responder.remove(owner: first)   // a late teardown of the replaced owner

        #expect(responder.hasSessionHandler)
        #expect(await responder.respond(to: Self.pushContent(), identifier: "apns-1") == .handledBySession)
        #expect(handled.items == ["second:apns-1"])
        #expect(spy.addedRequests.isEmpty, "the record answered while a session handler was installed")

        responder.remove(owner: second)
        #expect(!responder.hasSessionHandler)
    }

    @Test("an account's session end forgets only its own record")
    func forgetClearsOnlyTheOwnRecord() {
        let responder = Self.responder(SpyNotificationCenter())
        responder.record(account: "acct-b", preferences: nil)
        responder.forget(account: "acct-a")
        #expect(responder.canRespond, "account A's teardown cleared account B's record")
        responder.forget(account: "acct-b")
        #expect(!responder.canRespond)
    }

    @Test("the spy center keeps every request added concurrently while it is read", .timeLimit(.minutes(1)))
    func spyCenterIsSafeUnderConcurrentAdds() async {
        // The scheduler's adds run on the global executor while a @MainActor
        // test polls the pending set: the spy must not race them.
        let spy = SpyNotificationCenter()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<2_000 {
                group.addTask {
                    try? await spy.addRequest(UNNotificationRequest(
                        identifier: "cf.local.stress.\(index)", content: UNMutableNotificationContent(), trigger: nil
                    ))
                }
            }
            for _ in 0..<200 { _ = spy.pendingIdentifiers.count }
        }
        #expect(spy.pendingIdentifiers.count == 2_000)
        #expect(spy.addedRequests.count == 2_000)
    }

    @Test("a tap routes and returns at once")
    func tapRoutes() async {
        var routed: [URL] = []
        let outcome = await PushResponseDispatch.dispatch(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["type": "reading_reminder", "route": "chapterflow://home"],
            route: { routed.append($0) },
            snooze: { Issue.record("a tap must not snooze") }
        )
        #expect(outcome == .routed(URL(string: "chapterflow://home")!))
        #expect(routed == [URL(string: "chapterflow://home")!])
    }
}

// MARK: - Test doubles

/// A scheduling center whose `addRequest` suspends until the test releases it.
private final class GatedSchedulingCenter: NotificationSchedulingCenter, @unchecked Sendable {
    private let lock = NSLock()
    private let addStarted = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var release: CheckedContinuation<Void, Never>?
    private var released = false
    private var addedStorage: [UNNotificationRequest] = []

    var added: [UNNotificationRequest] { lock.withLock { addedStorage } }

    func isAuthorized() async -> Bool { true }

    func addRequest(_ request: UNNotificationRequest) async throws {
        addStarted.continuation.yield(())
        addStarted.continuation.finish()
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if released { return true }
                release = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        lock.withLock { addedStorage.append(request) }
    }

    func waitForAddToStart() async -> Bool {
        // Swift Testing cancels the test at its time limit. A stream read
        // observes that cancellation even if addRequest never starts.
        var iterator = addStarted.stream.makeAsyncIterator()
        return await iterator.next() != nil
    }

    func releaseAdd() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            defer { release = nil }
            return release
        }
        continuation?.resume()
    }

    func removeRequests(withIdentifiers ids: [String]) {}
    func removeAllPendingRequests() {}
    func pendingRequests() async -> [UNNotificationRequest] { added }
    func deliveredIdentifiers() async -> [String] { [] }
    func removeDeliveredRequests(withIdentifiers ids: [String]) {}
}

@MainActor
private final class HandledLog {
    var items: [String] = []
}

private final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

// MARK: - Foreground presentation gate

/// `NotificationPresentationGate`: who decides what `AppDelegate.willPresent`
/// shows, and that its completion is released at the bound whatever the check does.
@Suite("Foreground presentation gate")
@MainActor
struct NotificationPresentationGateTests {

    @Test("a session that ends after the next one installed its check removes nothing")
    func onlyTheInstallingOwnerRemovesTheCheck() async {
        let gate = NotificationPresentationGate()
        let first = UUID()
        let second = UUID()
        gate.install(owner: first) { _ in true }
        gate.install(owner: second) { _ in false }

        gate.remove(owner: first)
        #expect(gate.hasSessionCheck, "the first session's late teardown cleared the second session's check")
        #expect(await !gate.shouldPresent(LocalNotificationID.streakAtRisk), "the second session's answer no longer decides")

        gate.remove(owner: second)
        #expect(!gate.hasSessionCheck)
        #expect(await gate.shouldPresent(LocalNotificationID.streakAtRisk))
    }

    @Test("a check that outlives the bound shows the notification at the bound, and is cancelled there")
    func slowCheckFallsBackToShowing() async {
        let gate = NotificationPresentationGate()
        let checkEnded = PresentationLatch()
        let sawCancellation = CompletionFlag()
        gate.install(owner: UUID()) { _ in
            try? await Task.sleep(for: .seconds(30))
            if Task.isCancelled { sawCancellation.set() }
            checkEnded.release()
            return false
        }
        let start = ContinuousClock.now
        #expect(await gate.shouldPresent(LocalNotificationID.streakAtRisk, bound: .milliseconds(50)))
        #expect(ContinuousClock.now - start < .seconds(10), "willPresent waited for the check, not the bound")
        #expect(NotificationPresentationGate.bound <= .seconds(5))

        // Bounded wait for the check to end: cancelled at the bound, it wakes at once;
        // left running, it sleeps its 30 s and the watchdog ends this wait at 10 s.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(10))
            checkEnded.release()
        }
        await checkEnded.wait()
        watchdog.cancel()
        #expect(sawCancellation.isSet, "the check kept running after willPresent had answered at the bound")
    }

    @Test("a check that ignores cancellation still releases willPresent at the bound")
    func uncooperativeCheckIsStillBounded() async {
        let gate = NotificationPresentationGate()
        let latch = PresentationLatch()
        gate.install(owner: UUID()) { _ in
            await latch.wait()   // never observes cancellation
            return false
        }
        // Releases the check if the gate is still waiting on it, so this test cannot hang.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(5))
            latch.release()
        }
        let shown = await gate.shouldPresent(LocalNotificationID.streakAtRisk, bound: .milliseconds(50))
        let releasedBeforeAnswer = latch.released
        latch.release()
        watchdog.cancel()
        #expect(shown, "a check past the bound hid the notification")
        #expect(!releasedBeforeAnswer, "willPresent's answer waited for a check that ignores cancellation")
    }

    @Test("a check that answers within the bound decides")
    func timelyCheckDecides() async {
        let gate = NotificationPresentationGate()
        gate.install(owner: UUID()) { identifier in identifier != LocalNotificationID.streakAtRisk }
        #expect(await !gate.shouldPresent(LocalNotificationID.streakAtRisk))
        #expect(await gate.shouldPresent(LocalNotificationID.dailyReading))
    }
}

/// A wait that only `release()` ends; it never observes task cancellation.
private final class PresentationLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var released: Bool { lock.withLock { isReleased } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow: Bool = lock.withLock {
                if isReleased { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            isReleased = true
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }
}
