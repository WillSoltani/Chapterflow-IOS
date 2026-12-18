import Foundation
import CoreKit
import Models
import Networking

// MARK: - Protocol

public protocol NotificationInboxRepository: Sendable {
    /// One page of the inbox: the first for `cursor == nil`, else the page after
    /// the one whose `nextCursor` this is.
    ///
    /// The result says where its rows came from. Only the first page has a
    /// stored fallback: when its request fails and the account has a stored
    /// first page, that page comes back marked ``NotificationInboxOrigin/cache(failure:)``
    /// with the failure's class, never as if the server had answered. A later
    /// page that fails throws.
    func fetchNotifications(cursor: String?) async throws -> NotificationInboxFetch
    func markAllRead() async throws
    /// What the app still owes the user for mark-all-read, or the terminal
    /// outcome it has not yet been able to tell them about.
    ///
    /// Required rather than defaulted: a repository that silently answered
    /// `none` while retaining work would let the UI report the opposite of what
    /// the app is going to do.
    func markAllReadClaimState() async -> MarkAllReadClaimState
    /// Drops a retained mark-all-read at the user's request, so an owed mutation
    /// can never land after the user has decided against it.
    func discardMarkAllReadClaim() async
    /// Clears a terminal outcome once the user has been shown it.
    func acknowledgeMarkAllReadResolution() async
}

public extension NotificationInboxRepository {
    /// The first page of the inbox.
    func fetchNotifications() async throws -> NotificationInboxFetch {
        try await fetchNotifications(cursor: nil)
    }
}

// MARK: - Fetch result

/// The class of a failed inbox request, which decides what the screen says.
public enum NotificationInboxFailure: Sendable, Equatable {
    /// `AppError.offline`, and only that.
    case offline
    /// Everything else: a 5xx, a decode failure, a rate limit, a refused or
    /// expired session. The device may well be online.
    case couldNotRefresh

    public init(_ error: any Error) {
        if case AppError.offline = error {
            self = .offline
        } else {
            self = .couldNotRefresh
        }
    }
}

/// Where the rows of one fetch came from.
public enum NotificationInboxOrigin: Sendable, Equatable {
    /// The server answered this request.
    case server
    /// The request failed with `failure`; these are the account's stored rows
    /// from the last first page the server answered.
    case cache(failure: NotificationInboxFailure)
}

/// One page of the inbox and where it came from.
public struct NotificationInboxFetch: Sendable {
    public let response: NotificationsResponse
    public let origin: NotificationInboxOrigin

    public init(response: NotificationsResponse, origin: NotificationInboxOrigin) {
        self.response = response
        self.origin = origin
    }
}

// MARK: - Cache

/// UserDefaults-backed cache for the notification inbox.
/// Renders last-fetched data when the device is offline.
public struct NotificationInboxCache: @unchecked Sendable {
    private let defaults: UserDefaults
    private let defaultsKey: String
    private let pendingReadAllKey: String
    private let readAllResolutionKey: String

    public init(storageNamespace: String, defaults: UserDefaults = .standard) {
        precondition(!storageNamespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        self.defaults = defaults
        self.defaultsKey = "cf.notifications.inbox.v2.\(storageNamespace)"
        self.pendingReadAllKey = "cf.notifications.read-all.pending.v2.\(storageNamespace)"
        self.readAllResolutionKey = "cf.notifications.read-all.resolution.v2.\(storageNamespace)"
    }

    func store(_ response: NotificationsResponse) {
        guard let data = try? JSONEncoder().encode(response) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    func load() -> NotificationsResponse? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(NotificationsResponse.self, from: data)
    }

    // MARK: - Retained mark-all-read

    /// Retains a mark-all-read the user has asked for but the server has not yet
    /// acknowledged. Reuses the existing claim's id so a replay is the same
    /// logical mutation rather than a new one; `read-all` is itself idempotent
    /// server-side (`notifications/read-all`), so a duplicate delivery is safe.
    ///
    /// `cutoff` is the newest notification the user could see when they asked —
    /// the scope the unscoped server route cannot express — and a fresh request
    /// restarts the time and attempt budgets.
    @discardableResult
    func retainMarkAllRead(cutoff: Date, now: Date) -> RetainedMarkAllRead {
        let existing = pendingMarkAllRead()
        let claim = RetainedMarkAllRead(
            mutationId: existing?.mutationId ?? UUID().uuidString,
            cutoff: max(cutoff, existing?.cutoff ?? cutoff),
            retainedAt: now,
            attempts: 0
        )
        write(claim)
        // A new request supersedes whatever the last one ended as.
        defaults.removeObject(forKey: readAllResolutionKey)
        return claim
    }

    func pendingMarkAllRead() -> RetainedMarkAllRead? {
        guard let data = defaults.data(forKey: pendingReadAllKey) else { return nil }
        return try? JSONDecoder().decode(RetainedMarkAllRead.self, from: data)
    }

    func recordMarkAllReadAttempt(ifMatching claim: RetainedMarkAllRead) {
        guard let current = pendingMarkAllRead(), current.mutationId == claim.mutationId else { return }
        write(current.recordingAttempt())
    }

    func clearPendingMarkAllRead(ifMatching claim: RetainedMarkAllRead) {
        guard let current = pendingMarkAllRead(), current.mutationId == claim.mutationId else { return }
        defaults.removeObject(forKey: pendingReadAllKey)
    }

    /// Ends the claim without delivering it, keeping the reason so the user can
    /// be told that the mutation they asked for did not happen.
    func resolveMarkAllRead(_ resolution: MarkAllReadResolution, ifMatching claim: RetainedMarkAllRead) {
        guard let current = pendingMarkAllRead(), current.mutationId == claim.mutationId else { return }
        defaults.removeObject(forKey: pendingReadAllKey)
        defaults.set(resolution.rawValue, forKey: readAllResolutionKey)
    }

    func markAllReadResolution() -> MarkAllReadResolution? {
        guard let raw = defaults.string(forKey: readAllResolutionKey) else { return nil }
        return MarkAllReadResolution(rawValue: raw)
    }

    func clearMarkAllReadResolution() {
        defaults.removeObject(forKey: readAllResolutionKey)
    }

    /// Cancels the owed mutation outright at the user's request: nothing is
    /// replayed and there is no outcome left to report.
    func discardMarkAllRead() {
        defaults.removeObject(forKey: pendingReadAllKey)
        defaults.removeObject(forKey: readAllResolutionKey)
    }

    private func write(_ claim: RetainedMarkAllRead) {
        guard let data = try? JSONEncoder().encode(claim) else { return }
        defaults.set(data, forKey: pendingReadAllKey)
    }
}

// MARK: - Live

public struct LiveNotificationInboxRepository: NotificationInboxRepository {
    private let apiClient: any APIClientProtocol
    private let cache: NotificationInboxCache
    private let workPermit: SessionWorkPermit
    private let now: @Sendable () -> Date
    private let log = AppLog(category: .notifications)

    public init(
        apiClient: any APIClientProtocol,
        storageNamespace: String,
        defaults: UserDefaults = .standard,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.apiClient = apiClient
        self.cache = NotificationInboxCache(storageNamespace: storageNamespace, defaults: defaults)
        self.workPermit = workPermit
        self.now = now
    }

    public func fetchNotifications(cursor: String?) async throws -> NotificationInboxFetch {
        let ticket = try workPermit.begin()
        guard let cursor else { return try await fetchFirstPage(ticket: ticket) }
        // A later page is never settled against the claim (its scope is what
        // the first page showed), never stored, and has no fallback: a stored
        // first page is not that page.
        let response: NotificationsResponse = try await apiClient.send(Endpoints.getNotifications(cursor: cursor))
        try workPermit.validate(ticket)
        log.info("Fetched a later inbox page: \(response.notifications.count) notifications")
        return NotificationInboxFetch(response: response, origin: .server)
    }

    private func fetchFirstPage(ticket: UInt64) async throws -> NotificationInboxFetch {
        do {
            let response: NotificationsResponse = try await apiClient.send(Endpoints.getNotifications())
            // Settle a retained mark-all-read AGAINST server truth rather than
            // ahead of it. The deployed route marks every unread row read and
            // takes no cursor, so replaying it before the read would consume
            // notifications that arrived after the user asked — and they could
            // never render as unread even once.
            let settled = await settleRetainedMarkAllRead(ticket: ticket, against: response)
            try workPermit.commit(ticket) {
                cache.store(settled)
            }
            log.info("Fetched \(settled.notifications.count) notifications, \(settled.unreadCount) unread")
            return NotificationInboxFetch(response: settled, origin: .server)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let cached = cache.load() {
                let failure = NotificationInboxFailure(error)
                log.info("Inbox refresh failed (\(String(describing: failure))) — returning the stored first page, marked as stored")
                return NotificationInboxFetch(response: cached, origin: .cache(failure: failure))
            }
            throw error
        }
    }

    public func markAllRead() async throws {
        // Re-validate the session before posting so this account's write is
        // never attributed to a later one, and never sent after sign-out.
        let ticket = try workPermit.begin()
        // Retain the claim before transport: an offline failure or a kill must
        // leave durable work to resume, not a dropped user action. It is scoped
        // to what the user can actually see right now.
        let claim = cache.retainMarkAllRead(cutoff: latestSeenTimestamp(), now: now())
        do {
            try await postMarkAllRead()
        } catch {
            if isPermanentRejection(error) {
                // The server will answer the same way next time, so this is not
                // owed work: retaining it would add a doomed POST to every inbox
                // load. Keep the reason so the user can be told it did not run.
                cache.resolveMarkAllRead(.abandoned, ifMatching: claim)
                log.error("Mark-all-read was rejected — not retained")
            } else {
                log.error("Mark-all-read was not confirmed — retained for retry")
            }
            throw error
        }
        try workPermit.commit(ticket) {
            cache.clearPendingMarkAllRead(ifMatching: claim)
        }
        log.info("All notifications marked as read")
    }

    public func markAllReadClaimState() async -> MarkAllReadClaimState {
        if cache.pendingMarkAllRead() != nil { return .retained }
        switch cache.markAllReadResolution() {
        case .superseded: return .supersededByNewerNotifications
        case .abandoned: return .abandoned
        case nil: return .none
        }
    }

    public func discardMarkAllReadClaim() async {
        cache.discardMarkAllRead()
    }

    public func acknowledgeMarkAllReadResolution() async {
        cache.clearMarkAllReadResolution()
    }

    // MARK: - Retained mark-all-read

    /// Settles a retained mark-all-read against the inbox the server just
    /// returned, and reports what the user should now see.
    ///
    /// It is replayed only while it can still express what the user asked for,
    /// and only inside its time and attempt budget. Every other outcome ends the
    /// claim with a reason instead of leaving it to cost a request forever.
    private func settleRetainedMarkAllRead(
        ticket: UInt64,
        against response: NotificationsResponse
    ) async -> NotificationsResponse {
        guard let claim = cache.pendingMarkAllRead() else { return response }

        guard response.holdsUnreadItems else {
            // The outcome the user asked for is already true on the server.
            cache.clearPendingMarkAllRead(ifMatching: claim)
            return response
        }
        if isOutOfBudget(claim) {
            cache.resolveMarkAllRead(.abandoned, ifMatching: claim)
            log.error("Retained mark-all-read gave up — budget exhausted")
            return response
        }
        if response.holdsUnreadOutside(cutoff: claim.cutoff) {
            cache.resolveMarkAllRead(.superseded, ifMatching: claim)
            log.info("Retained mark-all-read dropped — newer notifications arrived")
            return response
        }

        do {
            // The replay is still this account's write: prove the session is the
            // same one before transporting it and again before clearing it.
            try workPermit.validate(ticket)
            try await postMarkAllRead()
            try workPermit.commit(ticket) {
                cache.clearPendingMarkAllRead(ifMatching: claim)
            }
            log.info("Retained mark-all-read delivered")
            // The POST is the server's acknowledgement and nothing outside the
            // claim was unread, so all-read is server truth here, not a guess.
            return response.markedAllRead()
        } catch {
            if isPermanentRejection(error) {
                cache.resolveMarkAllRead(.abandoned, ifMatching: claim)
                log.error("Retained mark-all-read rejected permanently")
            } else {
                cache.recordMarkAllReadAttempt(ifMatching: claim)
                log.info("Retained mark-all-read still pending")
            }
            return response
        }
    }

    /// The newest notification the user has actually been shown, which scopes a
    /// mark-all-read they ask for now. Falls back to the current instant when
    /// nothing has been fetched yet — never to the distant past, which would
    /// scope the claim to nothing.
    private func latestSeenTimestamp() -> Date {
        cache.load()?.newestTimestamp ?? now()
    }

    private func isOutOfBudget(_ claim: RetainedMarkAllRead) -> Bool {
        if claim.attempts >= MarkAllReadClaimBudget.maxAttempts { return true }
        return now().timeIntervalSince(claim.retainedAt) >= MarkAllReadClaimBudget.timeToLive
    }

    /// True for failures the server will repeat for this same request (including a
    /// `.server` value carrying a `refusal`: a 400, 402 or typed 403). Transport,
    /// rate-limit, auth and server-side failures are all retryable and keep the
    /// claim.
    private func isPermanentRejection(_ error: any Error) -> Bool {
        guard let appError = error as? AppError else { return false }
        switch appError {
        case .invalidInput, .forbidden, .notFound, .server(_, _, _, _?):
            return true
        case .unauthenticated, .reauthRequired, .verifierUnavailable,
             .rateLimited, .offline, .server, .decoding:
            return false
        }
    }

    private func postMarkAllRead() async throws {
        // Server returns 200 with an empty or minimal body; we discard it.
        struct IgnoredBody: Decodable, Sendable {}
        let _: IgnoredBody = try await apiClient.send(Endpoints.postMarkAllNotificationsRead())
    }
}

#if DEBUG
// MARK: - Fake (tests + previews)

public final class FakeNotificationInboxRepository: NotificationInboxRepository, @unchecked Sendable {
    public var stubbedNotifications: [AppNotification]
    public var stubbedUnreadCount: Int
    public private(set) var markAllReadCallCount = 0
    public var shouldThrow: Bool = false
    /// Where the first page says it came from; `.cache` mimics a failed
    /// refresh that fell back to the stored page.
    public var stubbedFirstPageOrigin: NotificationInboxOrigin = .server
    /// The first page's `nextCursor`; `nil` makes it the last page.
    public var stubbedNextCursor: String?
    /// Later pages by the cursor that names them.
    public var stubbedLaterPages: [String: NotificationsResponse] = [:]
    /// What a failed `markAllRead()` leaves owed. Defaults to `none`, so a
    /// failure that retains nothing still reads as a plain failure.
    public var stubbedClaimState: MarkAllReadClaimState = .none
    public private(set) var discardClaimCallCount = 0
    public private(set) var acknowledgeResolutionCallCount = 0

    public init(notifications: [AppNotification] = [], unreadCount: Int = 0) {
        self.stubbedNotifications = notifications
        self.stubbedUnreadCount = unreadCount
    }

    public func fetchNotifications(cursor: String?) async throws -> NotificationInboxFetch {
        if shouldThrow { throw AppError.offline }
        if let cursor {
            guard let page = stubbedLaterPages[cursor] else { throw AppError.notFound }
            return NotificationInboxFetch(response: page, origin: .server)
        }
        return NotificationInboxFetch(
            response: NotificationsResponse(
                notifications: stubbedNotifications,
                unreadCount: stubbedUnreadCount,
                nextCursor: stubbedNextCursor,
                hasMore: stubbedNextCursor != nil
            ),
            origin: stubbedFirstPageOrigin
        )
    }

    public func markAllRead() async throws {
        if shouldThrow { throw AppError.offline }
        markAllReadCallCount += 1
        stubbedNotifications = stubbedNotifications.map {
            AppNotification(
                notificationId: $0.notificationId,
                type: $0.type,
                title: $0.title,
                body: $0.body,
                isRead: true,
                createdAt: $0.createdAt,
                deepLink: $0.deepLink
            )
        }
        stubbedUnreadCount = 0
        stubbedClaimState = .none
    }

    public func markAllReadClaimState() async -> MarkAllReadClaimState {
        stubbedClaimState
    }

    public func discardMarkAllReadClaim() async {
        discardClaimCallCount += 1
        stubbedClaimState = .none
    }

    public func acknowledgeMarkAllReadResolution() async {
        acknowledgeResolutionCallCount += 1
        stubbedClaimState = .none
    }
}
#endif
