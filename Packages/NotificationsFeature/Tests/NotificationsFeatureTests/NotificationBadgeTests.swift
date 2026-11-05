import Testing
import Foundation
@testable import NotificationsFeature
import CoreKit
import Models

// MARK: - App icon badge (CL-039, invariant 12)

/// Records every badge write, in order.
actor RecordingBadgeSink: NotificationBadgeSink {
    private(set) var writes: [Int] = []

    func setBadgeCount(_ count: Int) async {
        writes.append(count)
    }
}

@Suite("App icon badge — server-confirmed counts only")
struct NotificationBadgeTests {

    @Test("badge equals unreadCount after a fresh fetch, 0 after an acknowledged mark-all-read, unchanged after a cached fallback")
    @MainActor
    func badgeFollowsServerAnswers() async {
        let badge = RecordingBadgeSink()
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n2"), row("n1")], unread: 7))
        let model = NotificationInboxModel(repository: repo, badgeSink: badge)

        await model.fetch()
        #expect(await badge.writes == [7])

        // The stored first page carries an older count: it is not an answer.
        repo.firstPage = .cached(page([row("n2"), row("n1")], unread: 3), failure: .offline)
        await model.fetch()
        #expect(await badge.writes == [7])

        await model.markAllRead()
        #expect(repo.markAllReadCallCount == 1)
        #expect(await badge.writes == [7, 0])
    }

    @Test("a failed fetch or an unacknowledged mark-all-read never changes the badge")
    @MainActor
    func failuresNeverWriteTheBadge() async {
        let badge = RecordingBadgeSink()
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n1")], unread: 4, nextCursor: "c2"))
        let model = NotificationInboxModel(repository: repo, badgeSink: badge)
        await model.fetch()
        #expect(await badge.writes == [4])

        repo.firstPage = .failure(.server(code: "server_error", message: "boom", requestId: nil))
        await model.fetch()

        repo.laterPages["c2"] = .failure(.offline)
        await model.loadMore()

        // Retained for replay: owed, not done.
        repo.markAllReadError = .offline
        repo.claimState = .retained
        await model.markAllRead()
        #expect(model.markAllReadClaim == .retained)
        #expect(model.unreadCount == 4)

        // Rejected outright.
        repo.claimState = .abandoned
        repo.markAllReadError = .server(code: "server_error", message: "boom", requestId: nil)
        await model.markAllRead()

        #expect(await badge.writes == [4])
    }

    @Test("a later page the server answered sets the badge to that answer's unreadCount")
    @MainActor
    func laterPageIsAFreshAnswer() async {
        let badge = RecordingBadgeSink()
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n2")], unread: 2, nextCursor: "c2"))
        repo.laterPages["c2"] = .fresh(page([row("n1")], unread: 5, nextCursor: nil, hasMore: false))
        let model = NotificationInboxModel(repository: repo, badgeSink: badge)

        await model.fetch()
        await model.loadMore()

        #expect(model.unreadCount == 5)
        #expect(await badge.writes == [2, 5])
    }

    @Test("a reset drops a fetch answer that lands after it, badge included")
    @MainActor
    func resetDropsLateBadgeWrite() async {
        let badge = RecordingBadgeSink()
        let repo = GatedInboxRepository(response: page([row("n1")], unread: 9))
        let model = NotificationInboxModel(repository: repo, badgeSink: badge)

        let fetch = Task { await model.fetch() }
        await repo.waitUntilRequested()
        model.cancelAndReset()
        await repo.release()
        await fetch.value

        #expect(model.unreadCount == 0)
        #expect(await badge.writes.isEmpty)
    }

    /// The session end both `quiesce()` and `invalidate()` run (invariant 13):
    /// the AppFeature composition is pinned by
    /// `AppFeatureTests.NotificationBadgeTests."quiesce and invalidate set the badge to 0"`.
    @Test("a session end clears the inbox and sets the badge to 0, even over a late fetch answer")
    @MainActor
    func sessionEndZeroesTheBadge() async {
        let badge = RecordingBadgeSink()
        let repo = GatedInboxRepository(response: page([row("n1")], unread: 9))
        let model = NotificationInboxModel(repository: repo, badgeSink: badge)

        let fetch = Task { await model.fetch() }
        await repo.waitUntilRequested()
        await model.endSession()
        await repo.release()
        await fetch.value

        #expect(model.unreadCount == 0)
        #expect(model.notifications.isEmpty)
        #expect(await badge.writes == [0])
    }
}

// MARK: - The system writer

@Suite("App icon badge — system writer")
struct SystemBadgeSinkTests {

    actor Calls {
        var written: [Int] = []
        func record(_ count: Int) { written.append(count) }
    }

    @Test("the system writer writes nothing without badge authorization")
    func noWriteWithoutBadgeAuthorization() async {
        let calls = Calls()
        let sink = SystemBadgeSink(canBadge: { false }, write: { await calls.record($0) })

        await sink.setBadgeCount(3)
        await sink.setBadgeCount(0)

        #expect(await calls.written.isEmpty)
    }

    @Test("the system writer writes the count when badges are allowed")
    func writesWhenAuthorized() async {
        let calls = Calls()
        let sink = SystemBadgeSink(canBadge: { true }, write: { await calls.record($0) })

        await sink.setBadgeCount(3)
        await sink.setBadgeCount(0)

        #expect(await calls.written == [3, 0])
    }

    @Test("a write overtaken by a later one while it checked permission is dropped", .timeLimit(.minutes(1)))
    func overtakenWriteIsDropped() async {
        let calls = Calls()
        let gate = PermissionGate()
        let sink = SystemBadgeSink(canBadge: { await gate.check() }, write: { await calls.record($0) })

        // The first write parks inside its permission check.
        let first = Task { await sink.setBadgeCount(7) }
        await gate.waitUntilParked()
        // A later write (for example the session-end zero) completes meanwhile.
        await gate.openForEveryoneElse()
        await sink.setBadgeCount(0)
        await gate.releaseParked()
        await first.value

        #expect(await calls.written == [0])
    }
}

// MARK: - Helpers

/// Parks the first permission check until released; every later one answers at once.
private actor PermissionGate {
    private var parked: CheckedContinuation<Bool, Never>?
    private var parkedWaiters: [CheckedContinuation<Void, Never>] = []
    private var open = false

    func check() async -> Bool {
        if open { return true }
        return await withCheckedContinuation { continuation in
            parked = continuation
            parkedWaiters.forEach { $0.resume() }
            parkedWaiters.removeAll()
        }
    }

    func waitUntilParked() async {
        if parked != nil { return }
        await withCheckedContinuation { parkedWaiters.append($0) }
    }

    func openForEveryoneElse() { open = true }

    func releaseParked() {
        parked?.resume(returning: true)
        parked = nil
    }
}

/// Holds the first-page answer until released.
private actor GatedInboxRepository: NotificationInboxRepository {
    private let response: NotificationsResponse
    private var continuation: CheckedContinuation<Void, Never>?
    private var requestedWaiters: [CheckedContinuation<Void, Never>] = []

    init(response: NotificationsResponse) {
        self.response = response
    }

    func fetchNotifications(cursor: String?) async throws -> NotificationInboxFetch {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            requestedWaiters.forEach { $0.resume() }
            requestedWaiters.removeAll()
        }
        return NotificationInboxFetch(response: response, origin: .server)
    }

    func waitUntilRequested() async {
        if continuation != nil { return }
        await withCheckedContinuation { requestedWaiters.append($0) }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    func markAllRead() async throws {}
    func markAllReadClaimState() async -> MarkAllReadClaimState { .none }
    func discardMarkAllReadClaim() async {}
    func acknowledgeMarkAllReadResolution() async {}
}
