import CoreKit
import Foundation
import Models
import Networking
import Persistence

// The bounds the deployed `POST /book/me/reading-sessions` route enforces live
// in `Networking.ReadingSessionContract` (min/max deltaMs, the counted-gap
// ceiling, the banked ceiling). They are not mirrored here: one definition, read
// by the accrual, the wire bodies, and the outbox alike.

// MARK: - Protocol

/// Data boundary for all reader I/O: content loading, cursor tracking, reading-time
/// reporting, and local reading-position persistence.
///
/// Repositories are protocols so tests can inject in-memory fakes without the network.
public protocol ReaderRepository: Sendable {
    /// Fetches a chapter and the user's current progress from the server.
    func getChapter(bookId: String, n: Int, mode: String?) async throws -> ChapterResponse

    /// Opens a chapter for the reader: the content, the progress known now (or
    /// `nil` when nothing measured it), and the server's answer when the one
    /// chapter GET this open made is still in flight. The default reads
    /// ``getChapter(bookId:n:mode:)``, whose progress is always known.
    func openChapter(bookId: String, n: Int, mode: String?) async throws -> ReaderChapterOpen

    /// Advances the server cursor to `chapterId` (PATCH is forward-only;
    /// the caller is responsible for never sending a lower chapter number).
    func patchBookCursor(bookId: String, chapterId: String) async throws

    /// Opens a reading session and returns its identity.
    ///
    /// The identity is **client-side**: the deployed
    /// `POST /book/me/reading-sessions` answers `{ readingDay,
    /// trackedMinutesToday }` and issues no session id
    /// (`app/app/api/book/me/reading-sessions/route.ts:135`). It correlates the
    /// increments of one sitting and seeds their idempotency keys.
    func startReadingSession(bookId: String, chapterId: String) async -> String?

    /// Posts one measured increment of active reading.
    ///
    /// - Returns: `true` only when the server accepted the increment. A `false`
    ///   result means the time is still unrecorded, so the caller must keep it
    ///   banked and retry it under the same ``ReadingSessionAccrual/PendingPost``
    ///   identity rather than counting it as sent.
    func postReadingHeartbeat(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool

    /// Closes a reading session, posting any final measured increment.
    ///
    /// - Parameter post: `nil` when no measurable reading remains. The call is
    ///   still made so session teardown stays observable, but nothing is sent —
    ///   the deployed route has no lifecycle event and rejects a zero increment.
    /// - Returns: `true` only when a final increment was accepted.
    func endReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost?
    ) async -> Bool

    /// Durably queues a measured increment the server did NOT accept.
    ///
    /// Reading time measured offline used to live only in the reader model's
    /// accrual, which is per-push `@State`: popping the view or killing the app
    /// discarded it and the user recorded zero minutes for a session they
    /// really read. The increment is handed to the SYNC-03 outbox instead, so it
    /// converges on reconnect still carrying its own `occurredAt` — the key the
    /// route uses to pick the reading DAY (`…/reading-sessions/route.ts:56-60`).
    ///
    /// Both halves of that claim are wired: ``ReaderModel/onDisappear()``
    /// covers the view being popped, and ``ReaderModel/onEnterBackground()``
    /// — driven by the reader's `scenePhase` observer — covers the app being
    /// backgrounded and then killed, which never calls `.onDisappear`.
    ///
    /// Enqueuing the same interval twice is a no-op: the row's identity is
    /// derived from the book, chapter, session, and accrual token, and the
    /// outbox key is unique. That matters because the deployed route is not
    /// idempotent (`book-metrics-repo.ts:111`).
    ///
    /// - Parameter sessionId: the identity of the accrual that minted `post`,
    ///   and NOT optional. The accrual's token counter restarts at 1 per reader
    ///   model, so an identity shared between two sittings (a constant, a
    ///   literal fallback) mints one row id for two different intervals: the
    ///   second collides with the first, is reported durable, and its time is
    ///   dropped while being counted as recorded. The caller must therefore
    ///   supply an identity that is unique to the token space — see
    ///   ``ReaderModel/readingSessionIdentity``.
    ///
    /// - Returns: `true` only when the increment is durably owned by the
    ///   outbox. The caller must keep it banked otherwise — never both.
    func enqueueUnpostedReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool

    /// Makes one measured interval durable in the outbox BEFORE it is offered
    /// live — the background order (CL-018, ``ReadingTimeHandOff``). The row is
    /// the one ``enqueueUnpostedReadingSession(bookId:chapterId:sessionId:post:)``
    /// writes, under ``ReadingSessionKey``, the key the live post also carries.
    ///
    /// - Returns: `true` only when the row is durable AND this repository will
    ///   remove it in ``retireStagedReadingSession(bookId:chapterId:sessionId:post:)``.
    ///   The default answers `false`, and the caller then leaves the outbox as
    ///   that interval's only poster: a row that could not be retired after a
    ///   live post would be the same interval sent twice.
    func stageReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool

    /// Removes the row ``stageReadingSession(bookId:chapterId:sessionId:post:)``
    /// wrote, once the live post carrying the same key was accepted — or ended
    /// in cancellation, which ``LiveReaderRepository`` treats as possibly
    /// recorded on every path. A row the drain already holds in flight is left
    /// to the drain.
    func retireStagedReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async
    /// How many durable writes are queued for this account and not yet accepted
    /// by the server.
    ///
    /// The reader's own writes — the cursor advance, highlights, notes and
    /// bookmarks — are queued in the SYNC-03 outbox when they cannot land, which
    /// is what keeps them from being lost. This is how the screen says so; a
    /// queued write nothing shows reads exactly like a discarded one (AGENTS §13).
    ///
    /// Counts `pending`, `inflight` and `failed` rows. Quarantined rows are
    /// excluded: they are held for recovery, not waiting on a connection, and
    /// counting them in the offline pill would promise a sync that will not come.
    ///
    /// Non-throwing on purpose — this is a display signal, and a count that could
    /// not be read answers `0`, which the UI renders as *no claim* rather than as
    /// "everything synced".
    func pendingWriteCount() async -> Int

    /// Fetches the book-level state including per-chapter applicationStates.
    /// Used to drive the two-axis completion display (knowledge + application).
    func getBookState(bookId: String) async throws -> BookStateResponse

    /// Persists the reading position (block index) locally so it can be
    /// restored on the next open — even after changing font or theme.
    @MainActor
    func saveScrollPosition(bookId: String, chapterNumber: Int, blockIndex: Int)

    /// Returns the previously saved block index for a chapter, or `nil` if none.
    @MainActor
    func loadScrollPosition(bookId: String, chapterNumber: Int) -> Int?

    /// Fetches the full book manifest (chapter list + metadata) from the server.
    /// Used to populate the in-reader table of contents.
    /// Failures are handled gracefully by the caller — the reader still works without it.
    func getBookManifest(bookId: String) async throws -> BookManifest

    /// This book's server progress from the side-effect-free
    /// `GET /book/me/progress` (deployed `me/progress/route.ts:40-53`), or
    /// `nil` when the account has no row for it. Never a chapter GET, which
    /// runs `ensureUserBookStarted` and is an "open", not a refresh.
    func fetchBookProgress(bookId: String) async throws -> BookProgress?
}

// MARK: - Opening a chapter

/// A chapter as the reader opens it.
///
/// `ChapterResponse.progress` is non-optional, but a cache-first open cannot
/// always know progress: a chapter cached without its progress row has none,
/// and fabricating one (`currentChapterNumber = n`) suppressed chapter `n`'s
/// forward cursor PATCH. So "unknown" lives here, as `nil`.
public struct ReaderChapterOpen: Sendable {
    public let chapter: Chapter
    /// Progress known when the chapter opened; `nil` when nothing measured it.
    public let progress: BookProgress?
    /// The server's progress from the chapter GET this open already issued in
    /// the background (online, served from cache): `nil` when no request was
    /// made, and the task answers `nil` when it failed or its scope ended. The
    /// reader adopts it when it lands; no second chapter GET is ever made,
    /// because each one runs `ensureUserBookStarted` server-side.
    public let serverProgress: Task<BookProgress?, Never>?

    public init(chapter: Chapter, progress: BookProgress?, serverProgress: Task<BookProgress?, Never>? = nil) {
        self.chapter = chapter
        self.progress = progress
        self.serverProgress = serverProgress
    }
}

extension ReaderRepository {
    /// No progress source: unknown, so nothing is adopted.
    public func fetchBookProgress(bookId: String) async throws -> BookProgress? { nil }

    /// No staging: the outbox stays the only poster of a background interval.
    public func stageReadingSession(
        bookId: String, chapterId: String, sessionId: String, post: ReadingSessionAccrual.PendingPost
    ) async -> Bool { false }

    /// Nothing was staged, so there is nothing to retire.
    public func retireStagedReadingSession(
        bookId: String, chapterId: String, sessionId: String, post: ReadingSessionAccrual.PendingPost
    ) async {}

    public func openChapter(bookId: String, n: Int, mode: String?) async throws -> ReaderChapterOpen {
        let response = try await getChapter(bookId: bookId, n: n, mode: mode)
        return ReaderChapterOpen(chapter: response.chapter, progress: response.progress)
    }
}

// MARK: - Progress overview rows

/// The rows of the deployed `GET /book/me/progress` body,
/// `{ summary, books: [{ bookId, currentChapterNumber, unlockedThroughChapterNumber,
/// completedChapters, bestScoreByChapter, … }] }` (`me/progress/route.ts:40-53`).
///
/// `BookProgress` defaults a missing gate to chapter 1. A refresh must not adopt
/// that guess (unknown is not empty), so a row without its numbers is malformed:
/// the route always emits them (`_lib/progress-repo.ts:257-259` defaults them
/// server-side). `books` decodes lossily (RF2): a malformed or `null` element is
/// dropped and logged by `decodeLossy`, and every other row survives. A requested
/// book whose own row is present but malformed fails the read, because `nil`
/// means "no row".
struct ReaderProgressRows: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let bookId: String
        let progress: BookProgress

        private enum Keys: String, CodingKey {
            case bookId, currentChapterNumber, unlockedThroughChapterNumber, completedChapters
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            bookId = try container.decode(String.self, forKey: .bookId)
            _ = try container.decode(Int.self, forKey: .currentChapterNumber)
            _ = try container.decode(Int.self, forKey: .unlockedThroughChapterNumber)
            _ = try container.decode([Int].self, forKey: .completedChapters)
            progress = try BookProgress(from: decoder)
        }
    }

    /// Names only the `bookId` of an element, so a present-but-malformed row is known.
    private struct ListedBook: Decodable, Sendable {
        let bookId: String
    }

    private enum Keys: String, CodingKey {
        case books
    }

    let books: [Row]
    /// Every `bookId` the body lists, including rows that failed to decode.
    private let listedBookIds: Set<String>

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        books = try container.decodeLossy(Row.self, forKey: .books)
        listedBookIds = Set(try container.decodeLossy(ListedBook.self, forKey: .books).map(\.bookId))
    }

    /// This book's progress; `nil` when the body has no row for it. Throws
    /// `AppError.decoding` when its row is listed but malformed.
    func progress(for bookId: String) throws -> BookProgress? {
        if let row = books.first(where: { $0.bookId == bookId }) { return row.progress }
        guard listedBookIds.contains(bookId) else { return nil }
        throw AppError.decoding(DecodingError.dataCorrupted(DecodingError.Context(
            codingPath: [Keys.books],
            debugDescription: "progress.get row for the requested book is malformed"
        )))
    }
}
