import Foundation
import SwiftData
import Models
import Networking
import Persistence
import CoreKit
import os

/// Production ``AudioRepository`` — calls the ChapterFlow REST API and
/// downloads segment assets using `URLSession`.
public actor LiveAudioRepository: AudioRepository {

    private let client: any APIClientProtocol
    private let session: URLSession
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
        session: URLSession = .shared,
        container: ModelContainer? = nil,
        accountID: String = ""
    ) {
        self.client = client
        self.session = session
        self.container = container
        self.accountID = accountID
    }

    // MARK: - AudioRepository

    public func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        let endpoint = Endpoints.getAudioPlan(bookId: bookId, chapterNumber: chapterNumber)
        let response: AudioNarrationResponse = try await client.send(endpoint)
        return response.plan
    }

    public func downloadSegment(
        remoteURL: URL,
        segmentId: String,
        to directory: URL
    ) async throws -> URL {
        let localURL = directory.appending(path: "\(segmentId).mp3")
        if FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }
        let (tempURL, response) = try await session.download(from: remoteURL)
        if let http = response as? HTTPURLResponse, http.statusCode == 403 {
            throw AppError.server(code: "presigned_url_expired", message: "Segment URL expired", requestId: nil)
        }
        try FileManager.default.moveItem(at: tempURL, to: localURL)
        return localURL
    }

    public nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? {
        let url = directory.appending(path: "\(segmentId).mp3")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        listeningSeconds: Double?
    ) async throws {
        let endpoint = try Endpoints.postAudioSessionEvent(
            event: event,
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: sessionId,
            listeningSeconds: listeningSeconds
        )
        // Best-effort: ignore the response body (server returns a session record)
        let _: SessionEventResponse = try await client.send(endpoint)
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
        let mutationId = "audio-session:\(bookId):\(chapterNumber):"
            + "\(sessionId):\(post.token)"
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
                    occurredAt: post.occurredAt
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
