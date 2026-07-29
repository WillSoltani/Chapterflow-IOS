import Foundation
import Models
import Persistence

// MARK: - Reading-time limits

/// The bounds the deployed `POST /book/me/reading-sessions` route enforces on
/// the reading-time delta it accepts.
///
/// The route validates with `requireInteger(body.deltaMs, "deltaMs", { min: 1,
/// max: 3_600_000 })` and answers `400 invalid_input` outside that range — and
/// for a missing value. Mirrored here so the accrual logic and the transport
/// agree on what is reportable without either guessing.
public enum ReadingTimeLimits {
    /// Smallest delta the route accepts. Anything below this is not reportable
    /// and stays pending until it has grown.
    public static let minDeltaMs = 1
    /// Largest delta the route accepts in one request (one hour).
    public static let maxDeltaMs = 60 * 60 * 1000
}

// MARK: - Protocol

/// Data boundary for all reader I/O: content loading, cursor tracking, reading-time
/// reporting, and local reading-position persistence.
///
/// Repositories are protocols so tests can inject in-memory fakes without the network.
public protocol ReaderRepository: Sendable {
    /// Fetches a chapter and the user's current progress from the server.
    func getChapter(bookId: String, n: Int, mode: String?) async throws -> ChapterResponse

    /// Advances the server cursor to `chapterId` (PATCH is forward-only;
    /// the caller is responsible for never sending a lower chapter number).
    func patchBookCursor(bookId: String, chapterId: String) async throws

    /// Reports newly accrued active reading time for `bookId`.
    ///
    /// There is no server-side session identity to start or end: the deployed
    /// route accumulates a per-day total from the deltas it is sent. Reporting is
    /// therefore an *accounting* call, and the return value is what makes it
    /// truthful — the caller keeps whatever was not recorded and reports it again
    /// rather than assuming the write landed.
    ///
    /// - Parameters:
    ///   - deltaMs: Milliseconds of active reading not yet reported.
    ///   - occurredAt: When the reported window ended; the server buckets by day.
    /// - Returns: How many of those milliseconds the server recorded. `0` means
    ///   nothing was recorded. Never more than `deltaMs`.
    func reportReadingTime(bookId: String, deltaMs: Int, occurredAt: Date) async -> Int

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
}
