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
///
/// It also answers the two submission gates (V2-15): the account's
/// AI-processing consent (OD-09, keyed by ``consentNamespace``) and the
/// reader's Code of Conduct acceptance (OD-20, `GET`/`POST /book/me/terms`).
/// A repository built without a namespace can never report consent.
public actor ScenarioRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    private let modelContainer: ModelContainer?
    /// The account's opaque `storageNamespace`, the key of its AI-processing
    /// consent. `nil` is unknown: no consent can be read or recorded.
    public nonisolated let consentNamespace: String?
    private nonisolated let aiConsent: AIProcessingConsent
    /// The client the terms calls go through. Production passes ``apiClient``.
    private let termsClient: any APIClientProtocol
    /// Set once the server confirmed this reader's Conduct in this session.
    /// In memory only: a relaunch asks the server again.
    private var conductConfirmed = false

    // MARK: In-memory cache (keyed by "bookId/chapterNumber")

    /// Each chapter's list as the server last answered it, with that time.
    private var memCache: [String: (response: ScenariosResponse, fetchedAt: Date)] = [:]

    // MARK: Init

    /// - Parameters:
    ///   - consentNamespace: the account's `storageNamespace`. Defaults to
    ///     `nil`, which blocks every scenario submission.
    ///   - aiConsent: where the account's AI-processing decision is kept.
    public init(
        apiClient: some APIClientProtocol,
        modelContainer: ModelContainer? = nil,
        consentNamespace: String? = nil,
        aiConsent: AIProcessingConsent = AIProcessingConsent()
    ) {
        self.init(
            apiClient: apiClient,
            modelContainer: modelContainer,
            consentNamespace: consentNamespace,
            aiConsent: aiConsent,
            termsClient: apiClient
        )
    }

    init(
        apiClient: some APIClientProtocol,
        modelContainer: ModelContainer?,
        consentNamespace: String?,
        aiConsent: AIProcessingConsent,
        termsClient: any APIClientProtocol
    ) {
        self.apiClient = apiClient
        self.modelContainer = modelContainer
        self.consentNamespace = consentNamespace
        self.aiConsent = aiConsent
        self.termsClient = termsClient
    }

    // MARK: - Public: Fetch

    /// Fetches the user's and community scenarios for a chapter, with how
    /// fresh they are (invariant 15).
    ///
    /// A cache hit, or the in-memory copy served when offline, is `isFromCache`
    /// with the time the server answered (never re-stamped); `.offline` is
    /// thrown only when no copy exists.
    public func fetchScenarios(
        bookId: String,
        chapterNumber: Int,
        forceRefresh: Bool = false
    ) async throws -> EngagementRead<ScenariosResponse> {
        let key = cacheKey(bookId: bookId, chapterNumber: chapterNumber)
        if !forceRefresh, let cached = memCache[key] {
            return EngagementRead(value: cached.response, fetchedAt: cached.fetchedAt, isFromCache: true)
        }
        do {
            let resp: ScenariosResponse = try await apiClient.send(
                Endpoints.getScenarios(bookId: bookId, chapterNumber: chapterNumber)
            )
            let answeredAt = Date()
            memCache[key] = (resp, answeredAt)
            return EngagementRead(value: resp, fetchedAt: answeredAt, isFromCache: false)
        } catch AppError.offline {
            if let cached = memCache[key] {
                return EngagementRead(value: cached.response, fetchedAt: cached.fetchedAt, isFromCache: true)
            }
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

    /// The submission the server lists for an earlier send of this draft whose
    /// outcome was unknown, read fresh — or `nil` when it lists none, so the
    /// draft must still be sent.
    ///
    /// The title must match, and the submission must be one the unconfirmed
    /// send could have created: not among `priorSubmissionIds` (the
    /// submissions listed before that send), or, when no list had been read
    /// before it, created at or after `sentAt`. An older submission that only
    /// shares the title never stands in for the new draft. Among the
    /// candidates, one whose text matches is preferred: the server rewrites
    /// "you"/"your" in the scenario text (`normalizeScenarioPerspective`,
    /// route.ts:59-75), so text is a tie-breaker, not a requirement.
    public func serverHasSubmission(
        matching body: ScenarioPostBody,
        sentAt: Date,
        priorSubmissionIds: Set<String>?,
        bookId: String,
        chapterNumber: Int
    ) async throws -> UserScenario? {
        let fresh = try await fetchScenarios(bookId: bookId, chapterNumber: chapterNumber, forceRefresh: true).value
        let title = body.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = body.scenario.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = fresh.scenarios.filter { submission in
            guard submission.title == title else { return false }
            if let priorSubmissionIds { return !priorSubmissionIds.contains(submission.id) }
            return submission.createdAt >= sentAt
        }
        return candidates.first { $0.scenario == text } ?? candidates.first
    }

    // MARK: - Public: Submission gates (V2-15)

    /// Whether this account agreed to the AI-processing disclosure. Always
    /// `false` without a namespace: `nil` is refused here, and
    /// ``AIProcessingConsent`` never grants an empty one (unknown is never granted).
    public nonisolated var isAIProcessingConsentGranted: Bool {
        guard let consentNamespace else { return false }
        return aiConsent.isGranted(forAccount: consentNamespace)
    }

    /// Records the account's agreement to the AI-processing disclosure, and
    /// returns whether it is granted afterwards (`false` without a namespace:
    /// `nil` is refused here, and ``AIProcessingConsent`` records nothing for an
    /// empty one).
    @discardableResult
    public nonisolated func grantAIProcessingConsent() -> Bool {
        guard let consentNamespace else { return false }
        aiConsent.grant(forAccount: consentNamespace)
        return aiConsent.isGranted(forAccount: consentNamespace)
    }

    /// The reader's Code of Conduct decision from `GET /book/me/terms`, or
    /// `.confirmed` without a request once this session's server confirmed it.
    /// Throws on every failure, 404 included: the caller holds the gate.
    public func conductDecision() async throws -> TermsAcceptanceDecision {
        if conductConfirmed { return .confirmed }
        let status: TermsAcceptanceStatus = try await termsClient.send(Endpoints.getTermsStatus())
        return record(status.decision(for: [.conduct]))
    }

    /// `POST /book/me/terms` with `request`, which names only Conduct (it is
    /// the body ``conductDecision()`` returned), and the decision its `200` proves.
    public func acceptConduct(_ request: TermsAcceptanceBody) async throws -> TermsAcceptanceDecision {
        guard request.documents == [.conduct] else { return .unknown }
        let status: TermsAcceptanceStatus = try await termsClient.send(Endpoints.postTermsAcceptance(request))
        return record(status.decision(for: [.conduct]))
    }

    private func record(_ decision: TermsAcceptanceDecision) -> TermsAcceptanceDecision {
        if decision == .confirmed { conductConfirmed = true }
        return decision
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
                path: "/book/me/books/\(ticket.bookId.pathSegment)/chapters/\(ticket.chapterNumber)/scenarios",
                httpBody: bodyData
            )
            do {
                let resp: ScenarioResponse = try await apiClient.send(endpoint)
                // Replace local placeholder with server record
                let key = cacheKey(bookId: ticket.bookId, chapterNumber: ticket.chapterNumber)
                if let cached = memCache[key] {
                    var list = cached.response.scenarios.filter { $0.id != ticket.localScenarioId }
                    list.insert(resp.submission, at: 0)
                    memCache[key] = (ScenariosResponse(scenarios: list, community: cached.response.community), cached.fetchedAt)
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

    /// Adds the server's submission to a list the server already answered,
    /// keeping that list's time. With no answered list nothing is cached: a
    /// list holding only this submission is not the server's list.
    private func upsertMemory(_ scenario: UserScenario, bookId: String, chapterNumber: Int) {
        let key = cacheKey(bookId: bookId, chapterNumber: chapterNumber)
        guard let cached = memCache[key] else { return }
        var list = cached.response.scenarios
        if let idx = list.firstIndex(where: { $0.id == scenario.id }) {
            list[idx] = scenario
        } else {
            list.insert(scenario, at: 0)
        }
        memCache[key] = (ScenariosResponse(scenarios: list, community: cached.response.community), cached.fetchedAt)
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
