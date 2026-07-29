#if DEBUG
import Foundation
import CoreKit
import Models
import Persistence

// MARK: - Fake (in-memory)

/// An in-memory `ReaderRepository` for Previews and unit tests.
///
/// Initialise with no arguments for a successful load using the built-in
/// EMH chapter fixture, or pass a custom `Result` to simulate any state.
public final class FakeReaderRepository: ReaderRepository, @unchecked Sendable {

    // MARK: - Configuration

    /// Chapter to return from `getChapter`. Override to inject errors.
    public var chapterResponse: Result<ChapterResponse, Error>

    /// Book manifest to return from `getBookManifest`. Override to inject errors.
    public var manifestResponse: Result<BookManifest, Error>

    /// Book state to return from `getBookState`. Override to inject specific states.
    public var bookStateResponse: Result<BookStateResponse, Error>

    /// Whether `reportReadingTime` reports the delta as recorded. Set to `false`
    /// to simulate a server that did not accept the write.
    public var readingTimeIsRecorded = true

    /// When set, `reportReadingTime` awaits this after recording the call and
    /// before answering — so a test can tear the screen down while a report is
    /// genuinely in flight rather than hoping to hit a window.
    public var reportGate: (@Sendable () async -> Void)?

    /// Whether `reportReadingTime` answers `0` when its task has been cancelled.
    ///
    /// Models the *conservative* repository: one that cannot tell a cancelled
    /// request from a rejected one and so reports nothing recorded. The
    /// controller's guarantee — that teardown never cancels a report in flight —
    /// has to hold against that repository too, because a controller that leans on
    /// the repository's cancellation policy is one policy change away from billing
    /// the same minutes twice.
    public var readingTimeIsUnrecordedWhenCancelled = false

    /// Whether any `reportReadingTime` call observed its task cancelled.
    public private(set) var reportSawCancellation = false

    /// Recorded calls to `patchBookCursor` for assertion in unit tests.
    public private(set) var patchCursorCalls: [(bookId: String, chapterId: String)] = []

    /// When non-nil, `patchBookCursor` records the call and then throws this error.
    /// Set to `nil` to let a later attempt succeed (retry-after-failure tests).
    public var patchCursorError: AppError?

    /// Durable writes this fake reports as queued in the outbox.
    /// Answered by ``pendingWriteCount()``.
    public var queuedWrites = 0

    /// When `true`, `patchBookCursor` behaves like `LiveReaderRepository` offline:
    /// the advance is durably queued instead of applied, so it does not throw and
    /// ``queuedWrites`` grows.
    public var patchCursorQueuesInsteadOfApplying = false

    /// Recorded calls to `reportReadingTime`, in order.
    public private(set) var readingTimeReports: [ReadingTimeReport] = []

    /// Number of times `getBookState` has been called — used in tests to poll
    /// for book-state task completion without a fixed sleep.
    public private(set) var getBookStateCalls: Int = 0

    /// One reported window of active reading time.
    public struct ReadingTimeReport: Sendable {
        public let bookId: String
        public let deltaMs: Int
        public let occurredAt: Date
    }

    /// Total milliseconds this fake has been asked to record.
    public var totalReportedMs: Int { readingTimeReports.reduce(0) { $0 + $1.deltaMs } }

    /// In-memory position storage keyed by `"\(bookId).\(chapterNumber)"`.
    private var positions: [String: Int] = [:]

    // MARK: - Init

    /// Creates a fake repository that returns the built-in EMH chapter fixture.
    public init() {
        self.chapterResponse = .success(Self.makePreviewResponse())
        self.manifestResponse = .success(Self.makePreviewManifest())
        self.bookStateResponse = .success(Self.makeDefaultBookState())
    }

    /// Creates a fake repository with a custom response.
    public init(chapterResponse: Result<ChapterResponse, Error>) {
        self.chapterResponse = chapterResponse
        self.manifestResponse = .success(Self.makePreviewManifest())
        self.bookStateResponse = .success(Self.makeDefaultBookState())
    }

    // MARK: - ReaderRepository

    public func getChapter(bookId: String, n: Int, mode: String?) async throws -> ChapterResponse {
        switch chapterResponse {
        case .success(let r): return r
        case .failure(let e): throw e
        }
    }

    public func patchBookCursor(bookId: String, chapterId: String) async throws {
        patchCursorCalls.append((bookId: bookId, chapterId: chapterId))
        if patchCursorQueuesInsteadOfApplying {
            queuedWrites += 1
            return
        }
        if let patchCursorError { throw patchCursorError }
    }

    public func pendingWriteCount() async -> Int { queuedWrites }

    public func reportReadingTime(bookId: String, deltaMs: Int, occurredAt: Date) async -> Int {
        readingTimeReports.append(
            ReadingTimeReport(bookId: bookId, deltaMs: deltaMs, occurredAt: occurredAt)
        )
        await reportGate?()
        if Task.isCancelled {
            reportSawCancellation = true
            if readingTimeIsUnrecordedWhenCancelled { return 0 }
        }
        return readingTimeIsRecorded ? deltaMs : 0
    }

    public func getBookState(bookId: String) async throws -> BookStateResponse {
        getBookStateCalls += 1
        switch bookStateResponse {
        case .success(let r): return r
        case .failure(let e): throw e
        }
    }

    public func getBookManifest(bookId: String) async throws -> BookManifest {
        switch manifestResponse {
        case .success(let m): return m
        case .failure(let e): throw e
        }
    }

    public func saveScrollPosition(bookId: String, chapterNumber: Int, blockIndex: Int) {
        positions["\(bookId).\(chapterNumber)"] = blockIndex
    }

    public func loadScrollPosition(bookId: String, chapterNumber: Int) -> Int? {
        positions["\(bookId).\(chapterNumber)"]
    }

    // MARK: - Preview fixtures

    private static func makePreviewResponse() -> ChapterResponse {
        let json = """
        {
            "chapter": {
                "chapterId": "ch-ah-1",
                "number": 1,
                "title": "The Surprising Power of Atomic Habits",
                "readingTimeMinutes": 12,
                "activeVariant": "medium",
                "availableVariants": ["easy", "medium", "hard"],
                "content": {
                    "chapterBreakdown": {
                        "gentle": "Small habits compound into remarkable results over time.",
                        "direct": "1% better every day = 37x better in a year.",
                        "competitive": "Your competitors are sleeping. Compound your gains daily."
                    },
                    "keyTakeaways": [
                        {
                            "point": {
                                "gentle": "Tiny improvements each day create extraordinary long-term results.",
                                "direct": "Small consistent action beats big sporadic effort.",
                                "competitive": "Compound your edge daily."
                            },
                            "moreDetails": null
                        }
                    ]
                },
                "contentVariants": {
                    "easy": {
                        "chapterBreakdown": {
                            "gentle": "Small habits are the key.",
                            "direct": "1% better daily. Simple.",
                            "competitive": "Tiny daily wins add up."
                        }
                    },
                    "medium": {
                        "chapterBreakdown": {
                            "gentle": "Small habits compound into remarkable results over time.",
                            "direct": "1% better every day = 37x better in a year.",
                            "competitive": "Your competitors are sleeping."
                        },
                        "keyTakeaways": [
                            {
                                "point": {
                                    "gentle": "Tiny improvements each day create extraordinary results.",
                                    "direct": "Small consistent action beats big sporadic effort.",
                                    "competitive": "Compound your edge daily."
                                },
                                "moreDetails": null
                            }
                        ]
                    },
                    "hard": {
                        "chapterBreakdown": {
                            "gentle": "The mathematics of marginal gains reveals a counterintuitive truth.",
                            "direct": "Marginal gains compound exponentially.",
                            "competitive": "Elite performers understand that the gap is the relentless accumulation of marginal gains."
                        }
                    }
                },
                "examples": []
            },
            "progress": {
                "currentChapterNumber": 1,
                "unlockedThroughChapterNumber": 1,
                "completedChapters": [],
                "bestScoreByChapter": {},
                "preferredVariant": null,
                "progressRev": 1
            }
        }
        """
        // swiftlint:disable:next force_try
        return try! JSONDecoder.chapterFlow.decode(ChapterResponse.self, from: Data(json.utf8))
    }

    static func makePreviewManifest() -> BookManifest {
        let chapters = [
            BookManifestChapter(
                chapterId: "ch-ah-1",
                number: 1,
                title: "The Surprising Power of Atomic Habits",
                readingTimeMinutes: 12,
                chapterKey: "ch-key-1",
                quizKey: "quiz-key-1"
            ),
            BookManifestChapter(
                chapterId: "ch-ah-2",
                number: 2,
                title: "How Your Habits Shape Your Identity",
                readingTimeMinutes: 10,
                chapterKey: "ch-key-2",
                quizKey: "quiz-key-2"
            ),
            BookManifestChapter(
                chapterId: "ch-ah-3",
                number: 3,
                title: "How to Build Better Habits in 4 Simple Steps",
                readingTimeMinutes: 14,
                chapterKey: "ch-key-3",
                quizKey: "quiz-key-3"
            ),
            BookManifestChapter(
                chapterId: "ch-ah-4",
                number: 4,
                title: "The Man Who Didn't Look Right",
                readingTimeMinutes: 8,
                chapterKey: "ch-key-4",
                quizKey: nil
            ),
            BookManifestChapter(
                chapterId: "ch-ah-5",
                number: 5,
                title: "The Best Way to Start a New Habit",
                readingTimeMinutes: 11,
                chapterKey: "ch-key-5",
                quizKey: "quiz-key-5"
            ),
        ]
        let cover = Cover(emoji: "⚛️", color: "#1a1a2e")
        return BookManifest(
            bookId: "atomic-habits",
            title: "Atomic Habits",
            author: "James Clear",
            categories: ["Self-Help"],
            tags: ["habits", "productivity"],
            cover: cover,
            variantFamily: .emh,
            status: "published",
            latestVersion: 1,
            currentPublishedVersion: 1,
            updatedAt: "2024-01-01T00:00:00Z",
            chapters: chapters,
            totalReadingTimeMinutes: 55,
            chapterCount: 5
        )
    }

    private static func makeDefaultBookState() -> BookStateResponse {
        BookStateResponse(
            state: BookUserBookState(
                currentChapterId: "ch-ah-1",
                completedChapterIds: [],
                unlockedChapterIds: ["ch-ah-1"],
                chapterScores: [:],
                chapterCompletedAt: [:],
                lastReadChapterId: nil,
                lastOpenedAt: nil
            ),
            applicationStates: [:]
        )
    }
}
#endif
