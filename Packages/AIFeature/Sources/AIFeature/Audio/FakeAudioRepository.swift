import Foundation
import Models
import Networking

/// In-memory ``AudioRepository`` for SwiftUI `#Preview`s and unit tests.
///
/// Configure ``planToReturn`` for the happy path, ``errorToThrow`` to simulate
/// failures. Use ``fetchCallCount`` and ``planFetchHistory`` to assert call patterns.
public actor FakeAudioRepository: AudioRepository {

    // MARK: - Configuration

    /// The plan returned by ``fetchPlan(bookId:chapterNumber:)``.
    public var planToReturn: AudioNarrationPlan
    /// When non-nil, `fetchPlan` throws this error instead.
    public var errorToThrow: Error?
    /// Simulated download delay (seconds).
    public var downloadDelay: Double

    // MARK: - Observation

    public private(set) var fetchCallCount: Int = 0
    public private(set) var planFetchHistory: [(bookId: String, chapterNumber: Int)] = []
    public private(set) var downloadCallCount: Int = 0
    public private(set) var sessionEventCount: Int = 0

    /// One recorded delivery to
    /// ``postAudioSessionEvent(event:bookId:chapterNumber:sessionId:increment:)``.
    public struct SessionEvent: Sendable, Equatable {
        public let event: String
        public let bookId: String
        public let chapterNumber: Int
        public let sessionId: String?
        public let listeningSeconds: Double?
        /// The instant the interval ended, as it reached the transport. Recorded
        /// because it decides the server-side reading DAY, so a live post that
        /// dropped it credited a retry to the wrong day and no counter could see
        /// it happen.
        public let occurredAt: Date?
    }

    /// Every session delivery, in order, with the arguments it carried.
    public private(set) var sessionEventHistory: [SessionEvent] = []

    /// Every `listeningSeconds` value that actually reached the transport.
    ///
    /// A counter cannot see an increment that is inflated *between* the
    /// accrual and the wire (the deployed route does an unconditional
    /// `ADD totalActiveMs :delta`, `book-metrics-repo.ts:111`), so the
    /// argument itself is recorded and asserted on.
    public var postedListeningSeconds: [Double?] { sessionEventHistory.map(\.listeningSeconds) }

    /// Every `occurredAt` that actually reached the transport, in order.
    public var postedOccurredAt: [Date?] { sessionEventHistory.map(\.occurredAt) }

    // MARK: - Init

    /// - Parameters:
    ///   - downloadedPlans: chapters this fake reports as fully downloaded, so a
    ///     test can exercise a start that needs no network at all.
    ///   - offlineDirectory: the directory those downloads resolve against.
    public init(
        plan: AudioNarrationPlan = .makeFake(),
        errorToThrow: Error? = nil,
        downloadDelay: Double = 0,
        downloadedPlans: [AudioNarrationPlan] = [],
        offlineDirectory: URL? = nil
    ) {
        self.planToReturn = plan
        self.errorToThrow = errorToThrow
        self.downloadDelay = downloadDelay
        self.downloadedPlans = Dictionary(
            downloadedPlans.map { ("\($0.bookId)#\($0.chapterNumber)", $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        // A download with nowhere to live is not a download: default the
        // directory whenever plans were supplied, so a fixture cannot half-exist.
        self.offlineDirectory = offlineDirectory
            ?? (downloadedPlans.isEmpty ? nil : URL(fileURLWithPath: "/fake-audio-downloads"))
    }

    // MARK: - AudioRepository

    public func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        fetchCallCount += 1
        planFetchHistory.append((bookId, chapterNumber))
        if let err = errorToThrow { throw err }
        if downloadDelay > 0 {
            try await Task.sleep(for: .seconds(downloadDelay))
        }
        return planToReturn
    }

    public func downloadSegment(
        remoteURL: URL,
        segmentId: String,
        to directory: URL
    ) async throws -> URL {
        downloadCallCount += 1
        // Return a fake local URL — tests don't need real files.
        return directory.appending(path: "\(segmentId).mp3")
    }

    public nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? {
        // By default report nothing is cached (allows download path testing).
        return nil
    }

    // MARK: - Offline fixtures

    /// The directory downloaded segments would resolve against, or `nil` for a
    /// composition with no offline storage (the default).
    public nonisolated let offlineDirectory: URL?

    /// Plans this fake reports as playable with NO network, keyed by
    /// `<bookId>#<chapterNumber>`. Empty by default: a fake claims a download
    /// only when a test has actually given it one.
    ///
    /// Immutable, and read through `nonisolated` members, because the player
    /// resolves a download synchronously while loading — exactly as the live
    /// file-system checks are — and because an immutable `Sendable` value needs
    /// no lock and no concurrency escape hatch to be read from anywhere.
    private nonisolated let downloadedPlans: [String: AudioNarrationPlan]

    public nonisolated func downloadedPlan(
        bookId: String,
        chapterNumber: Int
    ) -> AudioNarrationPlan? {
        downloadedPlans["\(bookId)#\(chapterNumber)"]
    }

    public func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        sessionEventCount += 1
        sessionEventHistory.append(
            SessionEvent(
                event: event,
                bookId: bookId,
                chapterNumber: chapterNumber,
                sessionId: sessionId,
                listeningSeconds: Double(increment.deltaMs) / 1000,
                occurredAt: increment.occurredAt
            )
        )
    }

    /// One row this fake made durable.
    public struct DurableListeningRow: Sendable, Equatable {
        public let bookId: String
        public let chapterNumber: Int
        public let sessionId: String
        public let token: UInt64
        public let deltaMs: Int
        public let occurredAt: Date

        /// The identity the live repository derives, so a test can assert that
        /// two sittings cannot collide on one row.
        public var mutationId: String {
            "audio-session:\(bookId):\(chapterNumber):\(sessionId):\(token)"
        }
    }

    /// Every listening increment handed to the outbox, in order.
    public private(set) var durableListeningRows: [DurableListeningRow] = []
    /// When true the outbox REFUSES every row, so the caller's "keep it banked
    /// rather than report it recorded" branch is exercisable.
    public var refusesDurableListening = false

    public func setRefusesDurableListening(_ refuses: Bool) {
        refusesDurableListening = refuses
    }

    public func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        guard !refusesDurableListening else { return false }
        let row = DurableListeningRow(
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: sessionId,
            token: post.token,
            deltaMs: post.deltaMs,
            occurredAt: post.occurredAt
        )
        // The live store keys on a unique `mutationId`, so a repeated offer of
        // the same interval finds the existing row and is durable, not doubled.
        guard !durableListeningRows.contains(where: { $0.mutationId == row.mutationId }) else {
            return true
        }
        durableListeningRows.append(row)
        return true
    }
}

// MARK: - AudioNarrationPlan fake factory

public extension AudioNarrationPlan {
    /// A minimal synthetic plan suitable for previews and tests.
    static func makeFake(
        bookId: String = "b-atomic-habits",
        chapterNumber: Int = 1,
        chapterTitle: String = "The Habit Loop",
        bookTitle: String = "Atomic Habits",
        segmentDurations: [Double] = [10, 120, 185, 45]
    ) -> AudioNarrationPlan {
        let base = URL(string: "https://audio.example.com/")!
        let kinds: [AudioSegmentKind] = [.greeting, .body, .body, .takeaway]
        let segments: [AudioSegment] = zip(
            zip(kinds, segmentDurations).enumerated(),
            ["greeting-1", "body-1", "body-2", "takeaway-1"].prefix(segmentDurations.count)
        ).map { pair, segId in
            let (_, (kind, dur)) = pair
            return AudioSegment(
                segmentId: segId,
                kind: kind,
                url: base.appending(path: "\(segId).mp3"),
                durationSeconds: dur
            )
        }
        return AudioNarrationPlan(
            bookId: bookId,
            chapterNumber: chapterNumber,
            chapterTitle: chapterTitle,
            bookTitle: bookTitle,
            coverEmoji: "⚛️",
            coverColor: "#3B82F6",
            segments: segments
        )
    }
}
