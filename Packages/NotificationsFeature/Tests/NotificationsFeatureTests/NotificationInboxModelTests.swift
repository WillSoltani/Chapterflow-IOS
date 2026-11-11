import Testing
import Foundation
@testable import NotificationsFeature
import CoreKit
import Models

private let sampleNotifications: [AppNotification] = [
    AppNotification(
        notificationId: "n1",
        type: .badgeEarned,
        title: "Badge!",
        body: "You earned a badge.",
        isRead: false,
        createdAt: "2024-01-16T10:00:00Z"
    ),
    AppNotification(
        notificationId: "n2",
        type: .reviewDue,
        title: "Review",
        body: "Cards ready.",
        isRead: true,
        createdAt: "2024-01-15T08:00:00Z"
    ),
]

private actor SuspendedNotificationInboxRepository: NotificationInboxRepository {
    private var fetchContinuation: CheckedContinuation<NotificationInboxFetch, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func fetchNotifications(cursor: String?) async throws -> NotificationInboxFetch {
        await withCheckedContinuation { continuation in
            fetchContinuation = continuation
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    func markAllRead() async throws {}

    func markAllReadClaimState() async -> MarkAllReadClaimState { .none }

    func discardMarkAllReadClaim() async {}

    func acknowledgeMarkAllReadResolution() async {}

    func waitUntilFetchStarts() async {
        if fetchContinuation != nil { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func resumeFetch(with response: NotificationsResponse) {
        fetchContinuation?.resume(returning: NotificationInboxFetch(response: response, origin: .server))
        fetchContinuation = nil
    }
}

@Suite("NotificationInboxModel — fetch")
struct NotificationInboxModelFetchTests {

    @Test("fetch() populates notifications and unreadCount")
    @MainActor
    func fetchPopulatesState() async {
        let repo = FakeNotificationInboxRepository(
            notifications: sampleNotifications,
            unreadCount: 1
        )
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        #expect(model.notifications.count == 2)
        #expect(model.unreadCount == 1)
        #expect(model.isOffline == false)
        #expect(model.error == nil)
    }

    @Test("fetch() sets error when repo throws and inbox is empty")
    @MainActor
    func fetchSetsErrorOnEmptyInbox() async {
        let repo = FakeNotificationInboxRepository(notifications: [], unreadCount: 0)
        repo.shouldThrow = true
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        #expect(model.notifications.isEmpty)
        #expect(model.error != nil)
    }

    /// Authorized inversion (W5-NOTIFY-PUSH brief, "Authorized test inversions"):
    /// this replaces `"fetch() sets isOffline when repo throws but model already
    /// has data"`, which pinned CL-165 — every failure over rows on screen was
    /// labelled offline. Only `AppError.offline` is offline; a 500, a decode
    /// failure or a rate limit is "couldn't refresh", and none of them is a
    /// fresh answer.
    @Test("a failed refresh over cached rows reports couldn't-refresh for a 500 and offline only for AppError.offline")
    @MainActor
    func failedRefreshNamesItsFailureClass() async throws {
        let cases: [(AppError, NotificationInboxFailure)] = [
            (.server(code: "server_error", message: "boom", requestId: "r1"), .couldNotRefresh),
            (.decoding(CocoaError(.coderReadCorrupt)), .couldNotRefresh),
            (.rateLimited(retryAfter: 30), .couldNotRefresh),
            (.offline, .offline),
        ]
        for (failure, expected) in cases {
            let repo = ScriptedInboxRepository()
            repo.firstPage = .fresh(page(sampleNotifications, unread: 1))
            let model = NotificationInboxModel(repository: repo)
            await model.fetch()
            #expect(model.rowsOrigin == .fresh)

            // The live repository hands back the stored first page, marked as such.
            repo.firstPage = .cached(page(sampleNotifications, unread: 9), failure: NotificationInboxFailure(failure))
            await model.fetch()

            #expect(model.notifications.map(\.notificationId) == ["n1", "n2"])
            #expect(model.rowsOrigin == .cached)
            #expect(model.refreshFailure == expected)
            #expect(model.isOffline == (expected == .offline))
            // Not a fresh answer: the count the server gave last stays.
            #expect(model.unreadCount == 1)
            #expect(model.error == nil)

            // The same failure thrown outright (no stored page) is classified alike.
            repo.firstPage = .failure(failure)
            await model.fetch()
            #expect(model.rowsOrigin == .cached)
            #expect(model.refreshFailure == expected)
            #expect(model.unreadCount == 1)
        }
    }

    @Test("a cached first page on an empty inbox shows the saved rows without claiming a count")
    @MainActor
    func cachedFallbackOnEmptyInbox() async {
        let repo = ScriptedInboxRepository()
        repo.firstPage = .cached(page(sampleNotifications, unread: 4, nextCursor: "c2"), failure: .offline)
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()

        #expect(model.notifications.count == 2)
        #expect(model.rowsOrigin == .cached)
        #expect(model.isOffline)
        // The stored count is not an answer from this attempt.
        #expect(model.unreadCount == 0)
        // A stored page is no place to paginate from.
        #expect(model.hasMore == false)
    }

    @Test("a fresh answer after a failed refresh clears the banner")
    @MainActor
    func freshAnswerClearsTheBanner() async {
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page(sampleNotifications, unread: 1))
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        repo.firstPage = .failure(.server(code: "server_error", message: "boom", requestId: nil))
        await model.fetch()
        #expect(model.refreshFailure == .couldNotRefresh)

        repo.firstPage = .fresh(page(sampleNotifications, unread: 3))
        await model.fetch()
        #expect(model.refreshFailure == nil)
        #expect(model.rowsOrigin == .fresh)
        #expect(model.unreadCount == 3)
    }

    @Test("cancelAndReset blocks a late fetch result from publishing")
    @MainActor
    func resetRejectsLateFetch() async {
        let repo = SuspendedNotificationInboxRepository()
        let model = NotificationInboxModel(repository: repo)
        let fetchTask = Task { await model.fetch() }
        await repo.waitUntilFetchStarts()

        model.cancelAndReset()
        await repo.resumeFetch(
            with: NotificationsResponse(notifications: sampleNotifications, unreadCount: 1)
        )
        await fetchTask.value

        #expect(model.notifications.isEmpty)
        #expect(model.unreadCount == 0)
        #expect(model.isLoading == false)
        #expect(model.error == nil)
        #expect(model.isOffline == false)
    }
}

@Suite("NotificationInboxModel — mark all read")
struct NotificationInboxModelMarkAllReadTests {

    @Test("markAllRead() sets all isRead=true and unreadCount=0")
    @MainActor
    func markAllReadOptimistic() async {
        let repo = FakeNotificationInboxRepository(
            notifications: sampleNotifications,
            unreadCount: 1
        )
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        #expect(model.unreadCount == 1)

        await model.markAllRead()
        #expect(model.unreadCount == 0)
        #expect(model.notifications.allSatisfy { $0.isRead })
        #expect(repo.markAllReadCallCount == 1)
    }

    @Test("markAllRead() rolls back on server error")
    @MainActor
    func markAllReadRollsBackOnError() async {
        let repo = FakeNotificationInboxRepository(
            notifications: sampleNotifications,
            unreadCount: 1
        )
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        let previousUnread = model.unreadCount

        repo.shouldThrow = true
        await model.markAllRead()

        #expect(model.unreadCount == previousUnread)
        #expect(model.error != nil)
    }

    @Test("markAllRead() is a no-op when unreadCount is 0")
    @MainActor
    func markAllReadNoOpWhenAllRead() async {
        let allRead = sampleNotifications.map {
            AppNotification(
                notificationId: $0.notificationId,
                type: $0.type,
                title: $0.title,
                body: $0.body,
                isRead: true,
                createdAt: $0.createdAt
            )
        }
        let repo = FakeNotificationInboxRepository(notifications: allRead, unreadCount: 0)
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        await model.markAllRead()
        #expect(repo.markAllReadCallCount == 0)
    }
}

@Suite("NotificationInboxModel — badge count")
struct NotificationInboxModelBadgeTests {

    @Test("unreadCount reflects server value after fetch")
    @MainActor
    func unreadCountReflectsServer() async {
        let repo = FakeNotificationInboxRepository(
            notifications: sampleNotifications,
            unreadCount: 7
        )
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        #expect(model.unreadCount == 7)
    }

    @Test("unreadCount is 0 after markAllRead succeeds")
    @MainActor
    func unreadCountClearedAfterMarkAll() async {
        let repo = FakeNotificationInboxRepository(
            notifications: sampleNotifications,
            unreadCount: 1
        )
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        await model.markAllRead()
        #expect(model.unreadCount == 0)
    }
}

// MARK: - Scripted repository (shared by the pagination and badge suites)

/// One answer of ``ScriptedInboxRepository``.
enum ScriptedInboxAnswer {
    /// The server answered this request.
    case fresh(NotificationsResponse)
    /// The request failed and the stored first page came back, as
    /// `LiveNotificationInboxRepository` does.
    case cached(NotificationsResponse, failure: NotificationInboxFailure)
    /// The request failed with nothing to fall back to.
    case failure(AppError)
}

/// A repository whose every answer is set by the test, per cursor.
final class ScriptedInboxRepository: NotificationInboxRepository, @unchecked Sendable {
    var firstPage: ScriptedInboxAnswer = .fresh(page([], unread: 0))
    var laterPages: [String: ScriptedInboxAnswer] = [:]
    var markAllReadError: AppError?
    var claimState: MarkAllReadClaimState = .none
    private(set) var requestedCursors: [String?] = []
    private(set) var markAllReadCallCount = 0

    func fetchNotifications(cursor: String?) async throws -> NotificationInboxFetch {
        requestedCursors.append(cursor)
        let answer = cursor.map { laterPages[$0] ?? .failure(.notFound) } ?? firstPage
        switch answer {
        case .fresh(let response): return NotificationInboxFetch(response: response, origin: .server)
        case .cached(let response, let failure):
            return NotificationInboxFetch(response: response, origin: .cache(failure: failure))
        case .failure(let error): throw error
        }
    }

    func markAllRead() async throws {
        markAllReadCallCount += 1
        if let markAllReadError { throw markAllReadError }
    }

    func markAllReadClaimState() async -> MarkAllReadClaimState { claimState }
    func discardMarkAllReadClaim() async { claimState = .none }
    func acknowledgeMarkAllReadResolution() async { claimState = .none }
}

func page(
    _ rows: [AppNotification],
    unread: Int,
    nextCursor: String? = nil,
    hasMore: Bool? = nil
) -> NotificationsResponse {
    NotificationsResponse(
        notifications: rows,
        unreadCount: unread,
        nextCursor: nextCursor,
        hasMore: hasMore ?? (nextCursor != nil)
    )
}

func row(_ id: String, read: Bool = false, at createdAt: String = "2026-09-20T10:00:00Z") -> AppNotification {
    AppNotification(
        notificationId: id,
        type: .badgeEarned,
        title: "Title \(id)",
        body: "Body \(id)",
        isRead: read,
        createdAt: createdAt
    )
}

// MARK: - Pagination (CL-097)

@Suite("NotificationInboxModel — pagination")
struct NotificationInboxModelPaginationTests {

    @Test("load more appends the next page without duplicates until hasMore is false")
    @MainActor
    func loadMoreAppendsWithoutDuplicates() async {
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n5"), row("n4")], unread: 3, nextCursor: "c2"))
        // A row that moved across the page boundary arrives again on page 2.
        repo.laterPages["c2"] = .fresh(page([row("n4"), row("n3"), row("n2")], unread: 3, nextCursor: "c3"))
        repo.laterPages["c3"] = .fresh(page([row("n1")], unread: 3, nextCursor: nil, hasMore: false))
        let model = NotificationInboxModel(repository: repo)

        await model.fetch()
        #expect(model.hasMore)
        #expect(model.notifications.map(\.notificationId) == ["n5", "n4"])

        await model.loadMore()
        #expect(model.notifications.map(\.notificationId) == ["n5", "n4", "n3", "n2"])
        #expect(model.hasMore)

        await model.loadMore()
        #expect(model.notifications.map(\.notificationId) == ["n5", "n4", "n3", "n2", "n1"])
        #expect(model.hasMore == false)

        // Past the last page nothing is requested.
        await model.loadMore()
        #expect(repo.requestedCursors == [nil, "c2", "c3"])
        #expect(model.rowsOrigin == .fresh)
    }

    @Test("load more is offered only when the server says hasMore")
    @MainActor
    func loadMoreOnlyWhenHasMore() async {
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n1")], unread: 1, nextCursor: nil, hasMore: false))
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()

        #expect(model.hasMore == false)
        await model.loadMore()
        #expect(repo.requestedCursors == [nil])

        // hasMore without a cursor names no page: nothing to offer either.
        repo.firstPage = .fresh(page([row("n1")], unread: 1, nextCursor: nil, hasMore: true))
        await model.fetch()
        #expect(model.hasMore == false)
    }

    @Test("400 invalid_cursor restarts from the first page and says so")
    @MainActor
    func invalidCursorRestarts() async {
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n5"), row("n4")], unread: 2, nextCursor: "stale"))
        repo.laterPages["stale"] = .failure(.invalidInput(
            "The pagination cursor is malformed.",
            envelope: AppError.ServerEnvelope(
                code: "invalid_cursor",
                message: "The pagination cursor is malformed.",
                requestId: "r1"
            )
        ))
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()

        repo.firstPage = .fresh(page([row("n6"), row("n5")], unread: 1, nextCursor: "fresh"))
        await model.loadMore()

        #expect(repo.requestedCursors == [nil, "stale", nil])
        #expect(model.notifications.map(\.notificationId) == ["n6", "n5"])
        #expect(model.paginationNotice == .restartedFromFirstPage)
        #expect(model.hasMore)
        #expect(model.loadMoreFailure == nil)

        model.dismissPaginationNotice()
        #expect(model.paginationNotice == nil)
    }

    @Test("a failed load more keeps every row and reports the failure class")
    @MainActor
    func failedLoadMoreKeepsRows() async {
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n2")], unread: 1, nextCursor: "c2"))
        repo.laterPages["c2"] = .failure(.offline)
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()

        await model.loadMore()
        #expect(model.notifications.map(\.notificationId) == ["n2"])
        #expect(model.loadMoreFailure == .offline)
        // Still more to reach: the user can try again.
        #expect(model.hasMore)

        repo.laterPages["c2"] = .fresh(page([row("n1")], unread: 1, nextCursor: nil, hasMore: false))
        await model.loadMore()
        #expect(model.loadMoreFailure == nil)
        #expect(model.notifications.map(\.notificationId) == ["n2", "n1"])
    }

    @Test("a refresh replaces the paged rows with the new first page")
    @MainActor
    func refreshStartsOver() async {
        let repo = ScriptedInboxRepository()
        repo.firstPage = .fresh(page([row("n2")], unread: 1, nextCursor: "c2"))
        repo.laterPages["c2"] = .fresh(page([row("n1")], unread: 1, nextCursor: nil, hasMore: false))
        let model = NotificationInboxModel(repository: repo)
        await model.fetch()
        await model.loadMore()
        #expect(model.notifications.count == 2)

        repo.firstPage = .fresh(page([row("n3"), row("n2")], unread: 2, nextCursor: "c2"))
        await model.fetch()
        #expect(model.notifications.map(\.notificationId) == ["n3", "n2"])
        #expect(model.hasMore)
    }
}
