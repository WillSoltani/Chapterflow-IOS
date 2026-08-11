import Foundation
import Models
import Networking

/// Data access contract for the P6.2 audio narration feature.
///
/// Concrete implementations:
/// - ``LiveAudioRepository`` — calls the ChapterFlow REST API.
/// - ``FakeAudioRepository`` — in-memory fake for previews and tests.
public protocol AudioRepository: Sendable {

    /// Fetches the personalised narration plan for a chapter.
    ///
    /// `GET /book/books/{bookId}/chapters/{chapterNumber}/audio`
    ///
    /// Call again to refresh presigned URLs after a 403/expiry error.
    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan

    /// Downloads a single segment asset to a local file and returns its URL.
    ///
    /// - Parameters:
    ///   - remoteURL: Presigned source URL (call after fetching a fresh plan).
    ///   - segmentId: Stable identifier used as the local filename.
    ///   - directory: Directory to store the file in.
    /// - Returns: The local file URL.
    func downloadSegment(
        remoteURL: URL,
        segmentId: String,
        to directory: URL
    ) async throws -> URL

    /// Returns the local file URL for a downloaded segment, or `nil` if not cached.
    /// Implemented as `nonisolated` on actor types (file-system check only, no actor state).
    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL?

    /// Posts a listening-session event (start/heartbeat/end) to count audio time
    /// toward the user's reading sessions and streak.
    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        listeningSeconds: Double?
    ) async throws

    /// Makes one measured listening increment the server has not accepted
    /// DURABLE, in the account-scoped SYNC-03 outbox (WP-AUDIO-02).
    ///
    /// This is what stops a commute listened to in airplane mode, or a chapter
    /// finished seconds before the app is killed, from recording zero minutes:
    /// the row survives the process and is replayed by
    /// ``MutationKind/listeningSession`` dispatch, still carrying the instant the
    /// interval ended so it lands on the day it was listened to.
    ///
    /// The row identity is `audio-session:<bookId>:<chapterNumber>:<sessionId>:<token>`
    /// over a unique column, so re-offering the same interval is a no-op rather
    /// than a second additive increment — the deployed route reads no
    /// `Idempotency-Key` and adds every delivery it receives
    /// (`app/app/api/book/_lib/book-metrics-repo.ts:111`).
    ///
    /// - Parameter sessionId: identity minted per player instance. Never a shared
    ///   literal: `post.token` restarts at 1 for every accrual, so a constant
    ///   would make two sittings collide on one row — the second reported durable
    ///   while its measured time was silently dropped.
    /// - Returns: `true` only when the increment is durably recorded. `false`
    ///   means the caller still owns it and must keep it banked rather than
    ///   report it recorded.
    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool
}
