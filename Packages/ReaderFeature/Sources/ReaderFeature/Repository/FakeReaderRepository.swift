#if DEBUG
import Foundation
import CoreKit
import Models
import Networking
import Persistence

// MARK: - Fake (in-memory)

/// An in-memory `ReaderRepository` for Previews and unit tests.
///
/// Initialise with no arguments for a successful load using the built-in
/// EMH chapter fixture, or pass a custom `Result` to simulate any state.
///
/// The reader calls it from background tasks while a test reads its records on
/// the main actor, so every stored variable is ``Guarded``.
public final class FakeReaderRepository: ReaderRepository, @unchecked Sendable {

    /// A variable that may be read on one thread while another changes it.
    ///
    /// `_modify` holds the lock for the whole change, so an `append` or a `+=`
    /// is one step and never works on storage another thread is replacing.
    @propertyWrapper
    public final class Guarded<Value> {
        private let lock = NSLock()
        private var value: Value

        public init(wrappedValue: Value) { value = wrappedValue }

        public var wrappedValue: Value {
            get { lock.withLock { value } }
            _modify {
                lock.lock()
                defer { lock.unlock() }
                yield &value
            }
        }
    }

    // MARK: - Configuration

    /// Chapter to return from `getChapter`. Override to inject errors.
    @Guarded public var chapterResponse: Result<ChapterResponse, Error>

    /// Book manifest to return from `getBookManifest`. Override to inject errors.
    @Guarded public var manifestResponse: Result<BookManifest, Error>

    /// Book state to return from `getBookState`. Override to inject specific states.
    @Guarded public var bookStateResponse: Result<BookStateResponse, Error>

    /// Per-chapter answers, consulted before `chapterResponse`, so a test can
    /// move a reader between chapters with distinct `chapterId`s.
    @Guarded public var chapterResponsesByNumber: [Int: Result<ChapterResponse, Error>] = [:]

    /// Every chapter number requested through `getChapter`, in call order.
    @Guarded public private(set) var chapterRequests: [Int] = []

    /// The answer to `fetchBookProgress` (`GET /book/me/progress`); `nil` = no row.
    @Guarded public var bookProgressResponse: Result<BookProgress?, Error> = .success(nil)

    /// How many times `fetchBookProgress` was called.
    @Guarded public private(set) var bookProgressCalls = 0

    /// One ordered log of the reading-session calls across all chapters
    /// (`start:`, `heartbeat:`, `end:`, `outbox:` followed by the chapterId),
    /// so a test can prove one chapter's writes precede another's start.
    @Guarded public private(set) var sessionEventLog: [String] = []

    /// Whether a post answers "not recorded" when its task has been cancelled.
    ///
    /// Models the *conservative* repository: one that cannot tell a cancelled
    /// request from a rejected one. The controller's guarantee — that teardown
    /// never cancels a post in flight — has to hold against that repository too,
    /// because a controller that leans on the repository's cancellation policy is
    /// one policy change away from billing the same minutes twice.
    @Guarded public var incrementIsUnrecordedWhenCancelled = false

    /// Whether a post observed its task cancelled. The controller guarantees
    /// teardown never cancels a post in flight; this is how that is asserted
    /// rather than assumed.
    @Guarded public private(set) var postSawCancellation = false

    /// The sessionId returned by `startReadingSession` (nil simulates a server
    /// that issues none — which is what the deployed route actually does).
    @Guarded public var startSessionId: String? = "fake-session-id"

    /// Recorded calls to `patchBookCursor` for assertion in unit tests.
    @Guarded public private(set) var patchCursorCalls: [(bookId: String, chapterId: String)] = []

    /// Recorded calls to `startReadingSession`.
    @Guarded public private(set) var startSessionCalls: [(bookId: String, chapterId: String)] = []

    /// Recorded calls to `postReadingHeartbeat`.
    @Guarded public private(set) var heartbeatCalls: [HeartbeatCall] = []

    /// When non-nil, `patchBookCursor` records the call and then throws this error.
    /// Set to `nil` to let a later attempt succeed (retry-after-failure tests).
    @Guarded public var patchCursorError: AppError? = nil

    /// Durable writes this fake reports as queued in the outbox.
    /// Answered by ``pendingWriteCount()``.
    @Guarded public var queuedWrites = 0

    /// When `true`, `patchBookCursor` behaves like `LiveReaderRepository` offline:
    /// the advance is durably queued instead of applied, so it does not throw and
    /// ``queuedWrites`` grows.
    @Guarded public var patchCursorQueuesInsteadOfApplying = false

    /// Awaited inside `postReadingHeartbeat` and `endReadingSession` after the
    /// call is recorded and before it answers, so a test can hold a post
    /// genuinely IN FLIGHT and interleave another sender (teardown, a re-load)
    /// against it.
    @Guarded public var heartbeatBarrier: (@Sendable () async -> Void)? = nil

    /// Awaited inside `getBookManifest` before it answers, so a test can hold
    /// the manifest genuinely in flight and change the world underneath it —
    /// the account signing out while the reader's own book name is still on the
    /// wire (WP-LIVEACTIVITY-01).
    @Guarded public var manifestBarrier: (@Sendable () async -> Void)? = nil

    /// How many times `getBookManifest` has answered.
    @Guarded public private(set) var manifestCalls = 0

    /// Recorded calls to `endReadingSession`.
    @Guarded public private(set) var endSessionCalls: [SessionEventCall] = []

    /// Number of times `getBookState` has been called — used in tests to poll
    /// for book-state task completion without a fixed sleep.
    @Guarded public private(set) var getBookStateCalls: Int = 0

    /// One reported window of active reading time.
    public struct HeartbeatCall: Sendable {
        public let bookId: String
        public let chapterId: String
        public let sessionId: String?
        /// The measured increment offered to the server.
        public let deltaMs: Int
    }

    public struct SessionEventCall: Sendable {
        public let bookId: String
        public let chapterId: String
        public let sessionId: String?
        /// `nil` when the session ended with no measurable reading to report.
        public let deltaMs: Int?
    }

    /// Whether simulated posts are accepted. Set to `false` to exercise the
    /// caller's "keep the time banked" path.
    @Guarded public var acceptsIncrements = true

    /// Every attempted `enqueueUnpostedReadingSession` — the durable hand-off
    /// of reading time the server did not take. Recorded whether or not the
    /// simulated outbox accepts it.
    @Guarded public private(set) var outboxEnqueues: [OutboxEnqueue] = []

    /// Whether the simulated outbox accepts the hand-off. `false` exercises the
    /// caller's "keep it banked, do not report it recorded" path.
    @Guarded public var acceptsOutboxEnqueue = true

    public struct OutboxEnqueue: Sendable {
        public let bookId: String
        public let chapterId: String
        public let sessionId: String?
        public let deltaMs: Int
        public let occurredAt: Date
    }

    /// One increment offered to the server, whichever call carried it.
    public struct ReadingTimeReport: Sendable {
        public let bookId: String
        public let chapterId: String
        public let sessionId: String?
        public let deltaMs: Int
        public let occurredAt: Date
    }

    /// Every millisecond this fake was asked to record ON THE WIRE, in order,
    /// whether by a heartbeat or by the final post of a session teardown.
    ///
    /// The double-count assertion reads this: with ONE owner driving posts a
    /// measured interval appears exactly once, and a second owner measuring the
    /// same wall-clock stretch shows up as a second entry.
    @Guarded public private(set) var readingTimeReports: [ReadingTimeReport] = []

    /// The deltas of ``readingTimeReports``, in order.
    public var postedDeltasMs: [Int] { readingTimeReports.map(\.deltaMs) }

    /// Total milliseconds this fake has been asked to record on the wire.
    public var totalReportedMs: Int { postedDeltasMs.reduce(0, +) }

    /// In-memory position storage keyed by `"\(bookId).\(chapterNumber)"`.
    @Guarded private var positions: [String: Int] = [:]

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
        chapterRequests.append(n)
        switch chapterResponsesByNumber[n] ?? chapterResponse {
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

    public func startReadingSession(bookId: String, chapterId: String) async -> String? {
        startSessionCalls.append((bookId: bookId, chapterId: chapterId))
        sessionEventLog.append("start:\(chapterId)")
        return startSessionId
    }

    public func postReadingHeartbeat(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        sessionEventLog.append("heartbeat:\(chapterId)")
        heartbeatCalls.append(HeartbeatCall(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId, deltaMs: post.deltaMs
        ))
        recordReport(bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post)
        if let heartbeatBarrier { await heartbeatBarrier() }
        if Task.isCancelled {
            postSawCancellation = true
            if incrementIsUnrecordedWhenCancelled { return false }
        }
        return acceptsIncrements
    }

    public func endReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost?
    ) async -> Bool {
        sessionEventLog.append("end:\(chapterId)")
        endSessionCalls.append(SessionEventCall(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId, deltaMs: post?.deltaMs
        ))
        if let post {
            recordReport(bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post)
        }
        if post != nil, let heartbeatBarrier { await heartbeatBarrier() }
        if Task.isCancelled {
            postSawCancellation = true
            if incrementIsUnrecordedWhenCancelled { return false }
        }
        return post != nil && acceptsIncrements
    }

    public func enqueueUnpostedReadingSession(
        bookId: String,
        chapterId: String,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        sessionEventLog.append("outbox:\(chapterId)")
        outboxEnqueues.append(OutboxEnqueue(
            bookId: bookId,
            chapterId: chapterId,
            sessionId: sessionId,
            deltaMs: post.deltaMs,
            occurredAt: post.occurredAt
        ))
        return acceptsOutboxEnqueue
    }

    /// Every `stageReadingSession` — an interval made durable BEFORE it was
    /// offered live (the background order, CL-018). Recorded in call order in
    /// `sessionEventLog` as `stage:<chapterId>`; answered by
    /// ``acceptsOutboxEnqueue``, because it is the same simulated outbox.
    @Guarded public private(set) var stagedReadingSessions: [OutboxEnqueue] = []

    /// Every `retireStagedReadingSession`, logged as `retire:<chapterId>`.
    @Guarded public private(set) var retiredReadingSessions: [OutboxEnqueue] = []

    public func stageReadingSession(
        bookId: String, chapterId: String, sessionId: String, post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        sessionEventLog.append("stage:\(chapterId)")
        stagedReadingSessions.append(OutboxEnqueue(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId,
            deltaMs: post.deltaMs, occurredAt: post.occurredAt
        ))
        return acceptsOutboxEnqueue
    }

    public func retireStagedReadingSession(
        bookId: String, chapterId: String, sessionId: String, post: ReadingSessionAccrual.PendingPost
    ) async {
        sessionEventLog.append("retire:\(chapterId)")
        retiredReadingSessions.append(OutboxEnqueue(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId,
            deltaMs: post.deltaMs, occurredAt: post.occurredAt
        ))
    }

    private func recordReport(
        bookId: String,
        chapterId: String,
        sessionId: String?,
        post: ReadingSessionAccrual.PendingPost
    ) {
        readingTimeReports.append(ReadingTimeReport(
            bookId: bookId,
            chapterId: chapterId,
            sessionId: sessionId,
            deltaMs: post.deltaMs,
            occurredAt: post.occurredAt
        ))
    }

    public func getBookState(bookId: String) async throws -> BookStateResponse {
        getBookStateCalls += 1
        switch bookStateResponse {
        case .success(let r): return r
        case .failure(let e): throw e
        }
    }

    public func getBookManifest(bookId: String) async throws -> BookManifest {
        if let manifestBarrier { await manifestBarrier() }
        manifestCalls += 1
        switch manifestResponse {
        case .success(let m): return m
        case .failure(let e): throw e
        }
    }

    public func fetchBookProgress(bookId: String) async throws -> BookProgress? {
        bookProgressCalls += 1
        return try bookProgressResponse.get()
    }

    public func saveScrollPosition(bookId: String, chapterNumber: Int, blockIndex: Int) {
        positions["\(bookId).\(chapterNumber)"] = blockIndex
    }

    public func loadScrollPosition(bookId: String, chapterNumber: Int) -> Int? {
        positions["\(bookId).\(chapterNumber)"]
    }

    // MARK: - Preview fixtures

    /// A one-paragraph chapter `n` with its own `chapterId` and the progress the
    /// deployed chapter GET returns beside it (`chapters/[chapterNumber]/route.ts:59-83`).
    public static func makeChapterResponse(
        number: Int,
        chapterId: String,
        title: String,
        unlockedThrough: Int,
        current: Int? = nil,
        completed: [Int] = []
    ) -> ChapterResponse {
        let json = """
        {
            "chapter": {
                "chapterId": "\(chapterId)", "number": \(number), "title": "\(title)",
                "readingTimeMinutes": 10, "activeVariant": "medium",
                "availableVariants": ["easy", "medium", "hard"],
                "content": { "chapterBreakdown": { "gentle": "Body of \(title).",
                    "direct": "Body of \(title).", "competitive": "Body of \(title)." } },
                "contentVariants": {},
                "examples": []
            },
            "progress": {
                "currentChapterNumber": \(current ?? number),
                "unlockedThroughChapterNumber": \(unlockedThrough),
                "completedChapters": \(completed),
                "bestScoreByChapter": {}
            }
        }
        """
        // swiftlint:disable:next force_try
        return try! JSONDecoder.chapterFlow.decode(ChapterResponse.self, from: Data(json.utf8))
    }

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
