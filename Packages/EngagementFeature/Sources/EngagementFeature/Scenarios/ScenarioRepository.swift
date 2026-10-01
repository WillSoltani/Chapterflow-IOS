import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "scenarios")

// MARK: - ScenarioRepository

/// Manages scenario submissions for the apply-it axis.
///
/// Endpoints:
/// - `GET  /book/me/books/{bookId}/chapters/{n}/scenarios`
/// - `POST /book/me/books/{bookId}/chapters/{n}/scenarios` → `{submission, points}`
///
/// A submission is sent once and never queued (CL-109): no production path
/// writes a `PendingScenarioUpload` and no `local-` placeholder is ever shown as
/// submitted. A POST that cannot reach the server throws, and the caller keeps
/// the draft. Status and points are server-authoritative — never granted
/// client-side. ``syncPendingUploads()`` is an inert drainer kept for rows an
/// older build may have written; their schema is W5-SYNC-RESILIENCE's.
public actor ScenarioRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    private let modelContainer: ModelContainer?

    // MARK: In-memory cache (keyed by "bookId/chapterNumber")

    private var memCache: [String: ScenariosResponse] = [:]

    // MARK: Init

    public init(apiClient: some APIClientProtocol, modelContainer: ModelContainer? = nil) {
        self.apiClient = apiClient
        self.modelContainer = modelContainer
    }

    // MARK: - Public: Fetch

    /// Fetches the user's and community scenarios for a chapter.
    ///
    /// Falls back to the in-memory copy (as it was) when offline; throws
    /// `.offline` only when none exists.
    public func fetchScenarios(
        bookId: String,
        chapterNumber: Int,
        forceRefresh: Bool = false
    ) async throws -> ScenariosResponse {
        let key = cacheKey(bookId: bookId, chapterNumber: chapterNumber)
        if !forceRefresh, let cached = memCache[key] {
            return cached
        }
        do {
            let resp: ScenariosResponse = try await apiClient.send(
                Endpoints.getScenarios(bookId: bookId, chapterNumber: chapterNumber)
            )
            memCache[key] = resp
            return resp
        } catch AppError.offline {
            if let cached = memCache[key] { return cached }
            throw AppError.offline
        }
    }

    // MARK: - Public: Submit

    /// Submits a new scenario for a chapter, once. Never retried automatically:
    /// every accepted POST spends a daily slot and an AI moderation call.
    ///
    /// - Returns: ``ScenarioSubmitResult/accepted(_:)`` with the server's
    ///   submission, or ``ScenarioSubmitResult/acceptedDetailsUnavailable`` when
    ///   the server answered 2xx with a body this client cannot read (the
    ///   submission IS recorded; the caller refetches to show it).
    /// - Throws: `.offline` (the outcome is unknown: it may or may not have
    ///   reached the server) and every other failure. Nothing is queued.
    public func submitScenario(
        bookId: String,
        chapterNumber: Int,
        body: ScenarioPostBody
    ) async throws -> ScenarioSubmitResult {
        let endpoint = try Endpoints.postScenario(bookId: bookId, chapterNumber: chapterNumber, body: body)
        do {
            let resp: ScenarioResponse = try await apiClient.send(endpoint)
            upsertMemory(resp.submission, bookId: bookId, chapterNumber: chapterNumber)
            return .accepted(resp.submission)
        } catch AppError.decoding {
            // A 2xx whose body did not decode: accepted. Drop the cached list so
            // the next read shows the server's record.
            invalidate(bookId: bookId, chapterNumber: chapterNumber)
            log.warning("Scenario submit accepted; response body did not decode")
            return .acceptedDetailsUnavailable
        }
    }

    /// Whether the server already lists a submission of the user's with this
    /// draft's title and scenario text (read fresh). Asked before resending a
    /// draft whose earlier send had an unknown outcome.
    public func serverHasSubmission(
        matching body: ScenarioPostBody,
        bookId: String,
        chapterNumber: Int
    ) async throws -> UserScenario? {
        let fresh = try await fetchScenarios(bookId: bookId, chapterNumber: chapterNumber, forceRefresh: true)
        let title = body.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = body.scenario.trimmingCharacters(in: .whitespacesAndNewlines)
        // The server rewrites "you"/"your" in the scenario text
        // (`normalizeScenarioPerspective`, route.ts:59-75), so the title is the
        // reliable match and the text a tie-breaker.
        let sameTitle = fresh.scenarios.filter { $0.title == title }
        return sameTitle.first { $0.scenario == text } ?? sameTitle.first
    }

    // MARK: - Public: Sync outbox

    /// Replays all pending scenario uploads. Call when connectivity is restored.
    ///
    /// Successfully synced entries are removed from the outbox. Failed entries are
    /// back-offed with exponential delay.
    public func syncPendingUploads() async {
        guard let container = modelContainer else { return }
        let ctx = ModelContext(container)
        let now = Date()
        var descriptor = FetchDescriptor<PendingScenarioUpload>(
            predicate: #Predicate { $0.nextRetryAt <= now }
        )
        descriptor.sortBy = [SortDescriptor(\.createdAt)]
        guard let pending = try? ctx.fetch(descriptor) else { return }

        for ticket in pending {
            guard let bodyData = ticket.requestJSON.data(using: .utf8) else { continue }
            let endpoint = Endpoint(
                method: .post,
                path: "/book/me/books/\(ticket.bookId)/chapters/\(ticket.chapterNumber)/scenarios",
                httpBody: bodyData
            )
            do {
                let resp: ScenarioResponse = try await apiClient.send(endpoint)
                // Replace local placeholder with server record
                let key = cacheKey(bookId: ticket.bookId, chapterNumber: ticket.chapterNumber)
                if var cached = memCache[key] {
                    var list = cached.scenarios.filter { $0.id != ticket.localScenarioId }
                    list.insert(resp.submission, at: 0)
                    cached = ScenariosResponse(scenarios: list, community: cached.community)
                    memCache[key] = cached
                }
                ctx.delete(ticket)
                log.info("Scenario outbox sync succeeded: \(ticket.localScenarioId)")
            } catch AppError.offline {
                log.debug("Scenario outbox sync skipped (offline): \(ticket.localScenarioId)")
                break
            } catch {
                ticket.retryCount += 1
                let delay = min(pow(2.0, Double(ticket.retryCount)) * 30, 3_600)
                ticket.nextRetryAt = Date().addingTimeInterval(delay)
                log.warning("Scenario outbox sync failed: \(error). Next retry in \(delay)s")
            }
        }
        try? ctx.save()
    }

    // MARK: - Cache invalidation

    public func invalidate(bookId: String, chapterNumber: Int) {
        memCache.removeValue(forKey: cacheKey(bookId: bookId, chapterNumber: chapterNumber))
    }

    public func invalidateAll() {
        memCache.removeAll()
    }

    // MARK: - Private helpers

    private func cacheKey(bookId: String, chapterNumber: Int) -> String {
        "\(bookId)/\(chapterNumber)"
    }

    private func upsertMemory(_ scenario: UserScenario, bookId: String, chapterNumber: Int) {
        let key = cacheKey(bookId: bookId, chapterNumber: chapterNumber)
        let resp = memCache[key] ?? ScenariosResponse(scenarios: [], community: [])
        var list = resp.scenarios
        if let idx = list.firstIndex(where: { $0.id == scenario.id }) {
            list[idx] = scenario
        } else {
            list.insert(scenario, at: 0)
        }
        memCache[key] = ScenariosResponse(scenarios: list, community: resp.community)
    }
}

// MARK: - ScenarioSubmitResult

/// What a scenario POST that reached the server produced.
public enum ScenarioSubmitResult: Equatable, Sendable {
    /// The server's `submission` (status pending/approved/rejected).
    case accepted(UserScenario)
    /// 2xx, but the body could not be read: submitted, details unavailable.
    case acceptedDetailsUnavailable
}
