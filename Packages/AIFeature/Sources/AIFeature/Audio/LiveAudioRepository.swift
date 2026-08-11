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
    /// The account's download store — the SAME one `DownloadManager` writes
    /// segments into. This repository never writes an audio asset there: audio
    /// downloads have exactly one owner (`DownloadManager`, which enforces the
    /// storage cap, LRU eviction, Wi-Fi policy and the durable records the
    /// Settings screen reports), and a second writer would leave files that
    /// owner's inventory cannot see, count, or delete. It reads its files, and
    /// writes only its own small plan-metadata cache.
    private let downloadStore: FileStore?
    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "AudioRepository")

    public init(
        client: any APIClientProtocol,
        session: URLSession = .shared,
        container: ModelContainer? = nil,
        accountID: String = "",
        downloadStore: FileStore? = nil
    ) {
        self.client = client
        self.session = session
        self.container = container
        self.accountID = accountID
        self.downloadStore = downloadStore
    }

    // MARK: - AudioRepository

    public func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        let endpoint = Endpoints.getAudioPlan(bookId: bookId, chapterNumber: chapterNumber)
        let response: AudioNarrationResponse = try await client.send(endpoint)
        // Remember the plan so this chapter can start with no connection later.
        // The segments themselves are downloaded by `DownloadManager`; without
        // the plan the app has the bytes but not the order, the roles, or the
        // durations, and inventing any of those would be inventing the chapter.
        cachePlan(response.plan)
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
        // `DownloadManager` is the app's real producer of downloaded audio and
        // stores each segment under `audio_<segmentId>`
        // (`CachedDownloadedSegment.fileStoreKey`). Resolving that key is what
        // lets the player use downloads it did not make itself; the shared
        // constant is used rather than a second copy of the string so the two
        // sides cannot drift apart silently.
        let candidates = [
            directory.appending(path: CachedDownloadedSegment.fileStoreKey(segmentId: segmentId)),
            directory.appending(path: "\(segmentId).mp3")
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - Offline

    public nonisolated var offlineDirectory: URL? { downloadStore?.root }

    public nonisolated func downloadedPlan(
        bookId: String,
        chapterNumber: Int
    ) -> AudioNarrationPlan? {
        guard let downloadStore else { return nil }
        let name = Self.planCacheName(bookId: bookId, chapterNumber: chapterNumber)
        guard let data = try? downloadStore.read(named: name),
              let plan = try? JSONDecoder().decode(AudioNarrationPlan.self, from: data)
        else { return nil }
        // The cache is keyed by a sanitised name, so verify the identity it
        // actually carries rather than trusting the file it was found under.
        guard plan.bookId == bookId, plan.chapterNumber == chapterNumber else { return nil }
        // Every segment must be on disk. A partially evicted chapter is NOT
        // playable offline, and answering otherwise would send playback to
        // presigned URLs that are expired, unreachable, or both — the download
        // claim the device cannot back (AGENTS §15).
        guard !plan.segments.isEmpty else { return nil }
        let allPresent = plan.segments.allSatisfy {
            localURL(for: $0.segmentId, in: downloadStore.root) != nil
        }
        return allPresent ? plan : nil
    }

    /// Caches a fetched plan's metadata. Best effort: a failure here costs a
    /// later offline start, never a live one, so it is logged and swallowed
    /// rather than surfaced as a playback failure.
    private nonisolated func cachePlan(_ plan: AudioNarrationPlan) {
        guard let downloadStore else { return }
        do {
            let data = try JSONEncoder().encode(plan)
            try downloadStore.write(
                data,
                named: Self.planCacheName(
                    bookId: plan.bookId,
                    chapterNumber: plan.chapterNumber
                )
            )
        } catch {
            logger.debug("Audio plan cache write failed: \(error.localizedDescription)")
        }
    }

    /// File name for one chapter's cached plan. The book id is reduced to
    /// path-safe characters so an id carrying `/` or `..` cannot escape the
    /// store, and a digest of the FULL id is appended so two different ids
    /// cannot reduce to one file and serve each other's chapters.
    ///
    /// The digest is FNV-1a, not `Hasher`: `Hasher` is seeded per process, so a
    /// name derived from it would not survive a relaunch — which is the only
    /// moment this cache exists for.
    private nonisolated static func planCacheName(bookId: String, chapterNumber: Int) -> String {
        let safe = String(bookId.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        var digest: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in Data(bookId.utf8) {
            digest ^= UInt64(byte)
            digest = digest &* 0x100_0000_01b3
        }
        return "audio-plan_\(safe.prefix(48))_\(String(digest, radix: 36))_\(chapterNumber).json"
    }

    public func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        let endpoint = try Endpoints.postAudioSessionEvent(
            event: event,
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: sessionId,
            listeningSeconds: Double(increment.deltaMs) / 1000,
            occurredAt: increment.occurredAt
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
