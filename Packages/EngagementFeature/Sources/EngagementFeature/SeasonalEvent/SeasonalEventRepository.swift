import Foundation
import CoreKit
import Models
import Networking
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "seasonal-events")

// MARK: - SeasonalEventRepository

/// The data layer for seasonal events.
///
/// Exposes the three deployed event routes:
/// - `GET /book/events/active` → `{events:[definition & {participation?}]}`
/// - `POST /book/me/events/{id}/join` → `{participation, isNew}`
/// - `GET /book/me/events/{id}/progress` → `{progress}`, 404 `not_joined`
///
/// There is no progress POST: the server records event chapters itself
/// (OD-07), so the client only reads progress.
///
/// The repository stores the **server time offset** captured from the HTTP
/// `Date` response header when the active event is fetched. Callers use
/// ``serverTimeOffset`` to anchor countdowns to server clock instead of the
/// (potentially skewed) device clock.
public actor SeasonalEventRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol

    // MARK: In-memory cache

    private struct MemEntry<T: Sendable> {
        let value: T
        let storedAt: Date
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    private var memEvent: MemEntry<SeasonalEvent?>?
    private var memProgress: [String: MemEntry<EventProgress?>] = [:]

    private let eventTTL: TimeInterval = 5 * 60
    private let progressTTL: TimeInterval = 2 * 60

    // MARK: Server clock offset

    /// Seconds to add to the current device time to approximate server time.
    ///
    /// Populated from the HTTP `Date` header when ``fetchActiveEvent()`` succeeds.
    /// Zero when the header is absent or not yet fetched — falls back to device time.
    public private(set) var serverTimeOffset: TimeInterval = 0

    // MARK: Init

    public init(apiClient: some APIClientProtocol) {
        self.apiClient = apiClient
    }

    // MARK: - Fetch active event

    /// Returns the currently active event (`nil` when the server says none is
    /// running), with how fresh it is (invariant 15): a TTL hit is `isFromCache`
    /// with the time the server answered.
    ///
    /// Caches the result for `eventTTL`. Also captures the server time offset
    /// from the HTTP `Date` header so the model can display server-accurate countdowns.
    public func fetchActiveEvent(forceRefresh: Bool = false) async throws -> EngagementRead<SeasonalEvent?> {
        if !forceRefresh, let entry = memEvent, !entry.isStale(ttl: eventTTL) {
            return EngagementRead(value: entry.value, fetchedAt: entry.storedAt, isFromCache: true)
        }
        let (resp, serverDate): (ActiveEventResponse, Date?) = try await apiClient.sendWithServerDate(
            Endpoints.getActiveEvent()
        )
        let event = resp.event
        let answeredAt = Date()
        memEvent = MemEntry(value: event, storedAt: answeredAt)
        if let event {
            memProgress[event.eventId] = MemEntry(value: event.participation, storedAt: answeredAt)
        }
        // Compute offset from the server's claimed current time vs device time.
        if let serverDate {
            serverTimeOffset = serverDate.timeIntervalSinceReferenceDate - Date().timeIntervalSinceReferenceDate
        }
        return EngagementRead(value: event, fetchedAt: answeredAt, isFromCache: false)
    }

    // MARK: - Join event

    /// Joins the event and returns the server's participation item
    /// (`isNew == false` when the user had already joined).
    @discardableResult
    public func joinEvent(eventId: String) async throws -> JoinEventResponse {
        let endpoint = try Endpoints.joinEvent(eventId: eventId)
        let resp: JoinEventResponse = try await apiClient.send(endpoint)
        memProgress[eventId] = MemEntry(value: resp.participation, storedAt: Date())
        // The cached event no longer says "not joined": drop it so the next read
        // asks the server.
        memEvent = nil
        return resp
    }

    // MARK: - Event progress

    /// The user's participation in the event, or `nil` when the server answers
    /// 404 `not_joined` (the route's only 404, `progress/route.ts:20-22`), with
    /// how fresh it is: a TTL hit is `isFromCache` with the time it was answered.
    public func fetchEventProgress(
        eventId: String,
        forceRefresh: Bool = false
    ) async throws -> EngagementRead<EventProgress?> {
        if !forceRefresh, let entry = memProgress[eventId], !entry.isStale(ttl: progressTTL) {
            return EngagementRead(value: entry.value, fetchedAt: entry.storedAt, isFromCache: true)
        }
        do {
            let resp: EventProgressResponse = try await apiClient.send(Endpoints.getEventProgress(eventId: eventId))
            let answeredAt = Date()
            memProgress[eventId] = MemEntry(value: resp.progress, storedAt: answeredAt)
            return EngagementRead(value: resp.progress, fetchedAt: answeredAt, isFromCache: false)
        } catch AppError.notFound {
            let answeredAt = Date()
            memProgress[eventId] = MemEntry(value: nil, storedAt: answeredAt)
            log.debug("Event progress: not joined")
            return EngagementRead(value: nil, fetchedAt: answeredAt, isFromCache: false)
        }
    }

    // MARK: - Cache invalidation

    public func invalidateAll() {
        memEvent = nil
        memProgress.removeAll()
    }
}
