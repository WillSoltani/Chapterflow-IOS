import Foundation
import SwiftData
import Models
import Networking
import Persistence
import CoreKit
import os

/// Production ``AudioRepository`` — calls the ChapterFlow REST API and resolves
/// the segment files `DownloadManager` has already put on disk.
public actor LiveAudioRepository: AudioRepository {

    private let client: any APIClientProtocol
    /// The offline store that makes unaccepted listening durable. `nil` in the
    /// preview/compile-only compositions that have no store — every enqueue then
    /// answers `false`, so the caller keeps the time instead of being told it was
    /// recorded.
    private let container: ModelContainer?
    /// The account every durable row is written for. Non-optional by
    /// construction: an outbox row is private user data and is never written
    /// under `"anon"`/`"local"` (AGENTS §9).
    private let accountID: String
    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "AudioRepository")

    public init(
        client: any APIClientProtocol,
        container: ModelContainer? = nil,
        accountID: String = ""
    ) {
        self.client = client
        self.container = container
        self.accountID = accountID
    }

    // MARK: - AudioRepository

    /// The deployed route answers with the RAW plan (`audio/route.ts:549`), so
    /// the body decodes straight into ``AudioNarrationPlan`` — which still
    /// accepts a `{ plan }` envelope as a fallback. Pinned against the deployed
    /// bytes by `AudioRepositoryContractTests.liveFetchPlanDecodesDeployedBody`.
    public func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        let endpoint = Endpoints.getAudioPlan(bookId: bookId, chapterNumber: chapterNumber)
        return try await client.send(endpoint)
    }

    public nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? {
        let localURL = directory.appending(path: "\(segmentId).mp3")
        return FileManager.default.fileExists(atPath: localURL.path) ? localURL : nil
    }

    public func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: KeyedListeningIncrement
    ) async throws {
        let endpoint = try Endpoints.postAudioSessionEvent(
            event: event,
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: sessionId,
            listeningSeconds: Double(increment.deltaMs) / 1000,
            occurredAt: increment.occurredAt,
            timezone: increment.increment.timezone
        )
        // Best-effort: ignore the response body (server returns a session record)
        let _: SessionEventResponse = try await client.send(
            endpoint, idempotencyKey: increment.idempotencyKey
        )
    }

    /// The SYNC-03 outbox row for one unaccepted listening increment.
    ///
    /// Field-for-field the JSON shape of `SyncEngine.ListeningSessionPayload`,
    /// reconstructed here because AIFeature must not depend on the sync package
    /// (`LiveReaderRepository` does the same for reading). Both sides use a plain
    /// `JSONEncoder`/`JSONDecoder`, so `occurredAt` round-trips exactly.
    private struct ListeningSessionOutboxPayload: Codable {
        let event: String
        let bookId: String
        let chapterNumber: Int
        let sessionId: String
        let deltaMs: Int
        let occurredAt: Date?
        /// The zone the interval was measured in (H6); absent when unknown.
        let timezone: String?
    }

    public func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        guard let container else { return false }
        // Fail closed rather than write private listening time under a
        // placeholder identity that no account's drain would ever claim.
        guard !accountID.isEmpty else { return false }
        // Deterministic identity: re-offering the same interval (a repeated
        // background flush, a teardown that runs twice) must not add a second
        // additive increment. `sessionId` is what makes it an identity rather
        // than a collision — `post.token` restarts at 1 per accrual.
        let mutationId = ListeningSessionKey.mutationId(
            bookId: bookId, chapterNumber: chapterNumber, sessionId: sessionId, token: post.token
        )
        do {
            let ctx = ModelContext(container)
            var existing = FetchDescriptor<PendingMutation>(
                predicate: #Predicate { $0.mutationId == mutationId }
            )
            existing.fetchLimit = 1
            if try ctx.fetch(existing).isEmpty == false { return true }
            let mutation = try PendingMutation.make(
                mutationId: mutationId,
                userId: accountID,
                kind: .listeningSession,
                payload: ListeningSessionOutboxPayload(
                    event: "handoff",
                    bookId: bookId,
                    chapterNumber: chapterNumber,
                    sessionId: sessionId,
                    deltaMs: post.deltaMs,
                    occurredAt: post.occurredAt,
                    timezone: post.timezone
                )
            )
            ctx.insert(mutation)
            try ctx.save()
            return true
        } catch {
            // Not durable, so the caller must keep the time banked rather than
            // report it recorded.
            logger.debug("Listening increment enqueue failed: \(error.localizedDescription)")
            return false
        }
    }
}

/// Minimal decodable for the reading-session event response (any shape is fine).
private struct SessionEventResponse: Decodable {}
