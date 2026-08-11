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

    /// The account-scoped directory downloaded segments resolve against, or
    /// `nil` when this composition has no offline storage.
    ///
    /// Resolved by the repository rather than passed in by every caller: the
    /// only production `play(...)` call site never had a directory to pass, so
    /// the whole offline path was unreachable and a downloaded chapter still
    /// demanded the network.
    nonisolated var offlineDirectory: URL? { get }

    /// The plan of a chapter that can be played with NO network — cached from a
    /// previous successful fetch, and only when every segment it names is
    /// present on disk.
    ///
    /// Returning a plan whose assets are missing would be a download claim the
    /// device cannot back (AGENTS §15): playback would fall through to presigned
    /// URLs that are expired, offline, or both. `nil` means "not playable
    /// offline", never "not downloaded" — the caller must not turn it into a
    /// user-facing claim about downloads.
    nonisolated func downloadedPlan(bookId: String, chapterNumber: Int) -> AudioNarrationPlan?

    /// Posts a listening-session event (start/heartbeat/end) to count audio time
    /// toward the user's reading sessions and streak.
    ///
    /// - Parameter increment: the measured span, taken WHOLE. It carries both
    ///   the milliseconds and the instant the interval ENDED, and the instant is
    ///   not decoration: it selects the server-side reading DAY
    ///   (`…/reading-sessions/route.ts:56-60`), and the accrual keeps a refused
    ///   interval banked for up to ``ReadingSessionContract/maxBankedMs`` (24 h)
    ///   and re-offers it verbatim. Passing a bare duration is how listening
    ///   measured at 23:58 and finally accepted at 00:05 landed on the wrong day.
    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws

    /// Makes one measured listening increment the server has not accepted
    /// DURABLE, in the account-scoped SYNC-03 outbox (WP-AUDIO-02).
    ///
    /// This is what stops measured listening from recording zero minutes when
    /// nothing can transmit it: a link that dies mid-chapter, a post the server
    /// refuses, a chapter finished seconds before the app is killed, and — since
    /// ``downloadedPlan(bookId:chapterNumber:)`` made offline playback reachable —
    /// a commute listened to from a downloaded chapter with the radio off. The
    /// row survives the process and is replayed by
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

public extension AudioRepository {
    /// Default for a composition with nowhere durable to read from — a preview,
    /// or a test double that is not exercising offline playback. It answers
    /// "there is no offline storage here", which is true of such a composition;
    /// it never answers "not downloaded" on behalf of one that has storage.
    nonisolated var offlineDirectory: URL? { nil }

    /// Default for the same compositions: nothing is playable offline.
    nonisolated func downloadedPlan(bookId: String, chapterNumber: Int) -> AudioNarrationPlan? {
        nil
    }
}
