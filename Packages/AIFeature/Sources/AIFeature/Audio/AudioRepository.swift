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

    /// Returns the local file URL for a downloaded segment, or `nil` if not cached.
    /// Implemented as `nonisolated` on actor types (file-system check only, no actor state).
    ///
    /// `downloadSegment(remoteURL:segmentId:to:)` used to sit beside this and has
    /// been REMOVED (AGENTS §3): its only caller was `AudioPlayer.downloadChapter`,
    /// which this package deleted because nothing in production reached it and
    /// because it wrote audio assets into storage owned by `DownloadManager` —
    /// the single owner that enforces the storage cap, its oldest-completed-first
    /// eviction, the Wi-Fi-only policy and the records the Settings storage
    /// figure is computed from. Reading a file that owner put on disk is safe; writing one around it
    /// is not, so only the read survives.
    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL?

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
    /// refuses, a chapter finished seconds before the app is killed. The row
    /// survives the process and is replayed by ``MutationKind/listeningSession``
    /// dispatch, still carrying the instant the interval ended so it lands on the
    /// day it was listened to.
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
