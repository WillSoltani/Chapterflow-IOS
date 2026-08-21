import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import Testing
@testable import LibraryFeature

// MARK: - Probes

/// A segment downloader that writes real bytes to the destination, so the
/// FileStore afterwards holds exactly what a real transfer would have left.
actor WritingSegmentDownloader: SegmentDownloading {
    nonisolated let sessionIdentifier = "test.honest.segment.session"
    private let byteCount: Int
    private let writesFile: Bool
    private(set) var downloadCount = 0

    init(byteCount: Int = 4096, writesFile: Bool = true) {
        self.byteCount = byteCount
        self.writesFile = writesFile
    }

    func download(from url: URL, to destination: URL) async throws {
        downloadCount += 1
        guard writesFile else { return }
        try Data(repeating: 0xAB, count: byteCount).write(to: destination, options: .atomic)
    }

    func cancelAll() async {}
    func invalidate() async {}
}

/// A download operation that blocks until cancelled — stands in for a transfer
/// that is still in flight when the observing screen goes away.
struct BlockingDownloadOperation: Sendable {
    let started = AsyncStream<Void>.makeStream()

    func run() async throws {
        started.continuation.yield(())
        let blocker = AsyncStream<Void>.makeStream()
        await withTaskCancellationHandler {
            for await _ in blocker.stream {}
        } onCancel: {
            blocker.continuation.finish()
        }
        try Task.checkCancellation()
    }
}

/// A download operation whose FIRST run blocks until cancelled and whose later
/// runs return at once, so an unwanted auto-restart surfaces as an extra started
/// run rather than hanging the test.
actor GatedDownloadOperation {
    nonisolated let started = AsyncStream<Void>.makeStream()
    private var invocations = 0

    func run() async throws {
        invocations += 1
        let isFirst = invocations == 1
        started.continuation.yield(())
        guard isFirst else { return }
        let blocker = AsyncStream<Void>.makeStream()
        await withTaskCancellationHandler {
            for await _ in blocker.stream {}
        } onCancel: {
            blocker.continuation.finish()
        }
        try Task.checkCancellation()
    }
}

/// A transfer that stays pre-manifest until released, then reports progress —
/// the window in which nothing durable exists behind a running download.
actor StagedDownloadOperation {
    nonisolated let started = AsyncStream<Void>.makeStream()
    nonisolated let release = AsyncStream<Void>.makeStream()

    func run(
        bookId: String,
        emit: @Sendable (DownloadProgress) async -> Void
    ) async throws {
        started.continuation.yield(())
        for await _ in release.stream { break }
        try Task.checkCancellation()
        await emit(DownloadProgress(
            bookId: bookId,
            phase: .downloadingChapters(current: 1, total: 4),
            fractionCompleted: 0.25
        ))
        // Stay in flight so the reported progress is the transfer's real,
        // current state rather than a value that raced its own teardown.
        let blocker = AsyncStream<Void>.makeStream()
        await withTaskCancellationHandler {
            for await _ in blocker.stream {}
        } onCancel: {
            blocker.continuation.finish()
        }
        try Task.checkCancellation()
    }
}

/// A transfer that reports progress, waits, then reports a failure and ends.
///
/// The failure reaches every screen watching the run, but no durable record is
/// written behind it — the shape of a run whose `markDownloadFailed` write did
/// not land. Only the screen that watched it then holds the reason.
actor ReportedFailureOperation {
    nonisolated let started = AsyncStream<Void>.makeStream()
    nonisolated let release = AsyncStream<Void>.makeStream()
    private let message: String

    init(message: String) { self.message = message }

    func run(bookId: String, emit: @Sendable (DownloadProgress) async -> Void) async throws {
        await emit(DownloadProgress(
            bookId: bookId,
            phase: .downloadingChapters(current: 1, total: 4),
            fractionCompleted: 0.25
        ))
        started.continuation.yield(())
        for await _ in release.stream { break }
        try Task.checkCancellation()
        await emit(DownloadProgress(
            bookId: bookId,
            phase: .failed(message),
            fractionCompleted: 0.25
        ))
    }
}

/// A transfer whose FIRST run ends at once and whose SECOND run reports
/// progress in two beats, with a gate between them.
///
/// A screen holding the finished observer of the first run can then be caught
/// rendering the second run's first beat forever.
actor RelayDownloadOperation {
    nonisolated let secondReported = AsyncStream<Void>.makeStream()
    nonisolated let release = AsyncStream<Void>.makeStream()
    private var invocations = 0

    func run(bookId: String, emit: @Sendable (DownloadProgress) async -> Void) async throws {
        invocations += 1
        guard invocations > 1 else { return }
        await emit(DownloadProgress(
            bookId: bookId,
            phase: .downloadingChapters(current: 1, total: 4),
            fractionCompleted: 0.25
        ))
        secondReported.continuation.yield(())
        for await _ in release.stream { break }
        try Task.checkCancellation()
        await emit(DownloadProgress(
            bookId: bookId,
            phase: .downloadingChapters(current: 3, total: 4),
            fractionCompleted: 0.6
        ))
        let blocker = AsyncStream<Void>.makeStream()
        await withTaskCancellationHandler {
            for await _ in blocker.stream {}
        } onCancel: {
            blocker.continuation.finish()
        }
        try Task.checkCancellation()
    }
}

/// Holds the manager so an injected transfer can call back into the very
/// manager that is running it.
actor ManagerBox {
    private var manager: DownloadManager?

    func set(_ manager: DownloadManager) { self.manager = manager }

    /// Deletes the download of the book whose run is calling this.
    func deleteOwnDownload(bookId: String, userId: String) async {
        try? await manager?.deleteBookDownload(bookId: bookId, userId: userId)
    }
}

/// Main-actor flag so a bounded wait can observe work finishing in another
/// task without an unsafe capture.
@MainActor
final class CompletionFlag {
    private(set) var isSet = false
    func set() { isSet = true }
}

/// A silent LPCM WAV of an exact duration.
enum SilentAudio {
    static func write(to url: URL, seconds: Double) throws {
        let sampleRate = 8_000
        let dataSize = Int(Double(sampleRate) * seconds) * 2  // 16-bit mono
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func u32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func u16(_ value: UInt16) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        ascii("RIFF"); u32(UInt32(36 + dataSize)); ascii("WAVE")
        ascii("fmt "); u32(16); u16(1); u16(1); u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        ascii("data"); u32(UInt32(dataSize))
        data.append(Data(repeating: 0, count: dataSize))
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Harness

/// One account's download stack over an in-memory store, wired to stubbed
/// routes for a single-chapter book with one audio segment.
@MainActor
struct DownloadHarness {
    static let bookId = "honest-book"
    static let accountA = "account-a"
    static let segmentId = "honest-seg-1"
    /// The path of the object this harness's one segment is fetched from.
    static let segmentSourcePath = "/\(segmentId).m4a"

    /// The durable id that segment is recorded and stored under.
    static var segmentStorageId: String {
        DownloadedSegmentIdentity.storageId(forSourcePath: segmentSourcePath) ?? segmentId
    }

    /// The name that segment's bytes are stored under.
    ///
    /// Derived, not spelled out: a downloaded segment file is named after the
    /// audio OBJECT it came from (``DownloadedSegmentIdentity``), never after
    /// the plan's segment id, which the backend repeats across a book's
    /// chapters. Tests that look for the file ask here so they cannot drift from
    /// what the transfer actually writes.
    static var segmentFileKey: String {
        CachedDownloadedSegment.fileStoreKey(segmentId: segmentStorageId)
    }

    let manager: DownloadManager
    let resources: AccountPersistenceResources
    let api: MockAPIClient
    let preferences: AppPreferences
    let manifest: BookManifest
    let chapterNumber: Int
    let segmentDownloader: WritingSegmentDownloader

    static func make(
        namespace: String,
        operation: DownloadManager.DownloadOperation? = nil,
        segmentDownloader: WritingSegmentDownloader = WritingSegmentDownloader(),
        wifiOnly: Bool = false,
        isOnWifi: @escaping @Sendable () -> Bool = { true }
    ) async throws -> DownloadHarness {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "DownloadHonestStateTests-\(UUID().uuidString)")
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: namespace)
        let defaults = UserDefaults(suiteName: UUID().uuidString) ?? .standard
        let preferences = AppPreferences(defaults: defaults, keyPrefix: "\(namespace).")
        preferences.downloadOverWifiOnly = wifiOnly
        preferences.downloadStorageLimitGB = 0

        let chapter = Fixtures.chapterEMHChapter
        let api = MockAPIClient()
        let manifest = BookManifest(
            bookId: bookId,
            title: "Honest Book",
            author: "Tester",
            categories: [],
            tags: [],
            cover: nil,
            variantFamily: .unknown(""),
            chapters: [
                BookManifestChapter(
                    chapterId: chapter.chapterId,
                    number: chapter.number,
                    title: chapter.title,
                    readingTimeMinutes: 5,
                    chapterKey: nil,
                    quizKey: nil
                )
            ]
        )
        try await api.setStub(manifest, for: "/book/books/\(bookId)")
        try await api.setStub(
            Fixtures.chapterEMH, for: "/book/books/\(bookId)/chapters/\(chapter.number)"
        )
        try await api.setStub(
            Fixtures.quizSession,
            for: "/book/books/\(bookId)/chapters/\(chapter.number)/quiz"
        )
        try await api.setStub(
            AudioNarrationResponse(plan: AudioNarrationPlan(
                bookId: bookId,
                chapterNumber: chapter.number,
                chapterTitle: chapter.title,
                bookTitle: "Honest Book",
                coverEmoji: nil,
                coverColor: nil,
                segments: [
                    AudioSegment(
                        segmentId: segmentId,
                        kind: .body,
                        url: URL(string: "https://example.invalid\(segmentSourcePath)")!
                    )
                ]
            )),
            for: "/book/books/\(bookId)/chapters/\(chapter.number)/audio"
        )

        let manager = DownloadManager(
            resources: resources,
            apiClient: api,
            preferences: preferences,
            segmentSession: segmentDownloader,
            downloadOperation: operation,
            isOnWifi: isOnWifi
        )
        return DownloadHarness(
            manager: manager,
            resources: resources,
            api: api,
            preferences: preferences,
            manifest: manifest,
            chapterNumber: chapter.number,
            segmentDownloader: segmentDownloader
        )
    }

    /// Drives the real orchestration path and returns once the run ends.
    func runDownloadToCompletion() async throws {
        for await event in await manager.downloadBook(
            bookId: DownloadHarness.bookId,
            userId: DownloadHarness.accountA
        ) {
            if case .failed(let message) = event.phase {
                Issue.record("Download failed unexpectedly: \(message)")
            }
        }
    }

    /// Drives a run that is expected to fail and returns the reported message.
    @discardableResult
    func runDownloadExpectingFailure() async -> String? {
        var message: String?
        for await event in await manager.downloadBook(
            bookId: DownloadHarness.bookId,
            userId: DownloadHarness.accountA
        ) {
            if case .failed(let reported) = event.phase { message = reported }
            if case .complete = event.phase {
                Issue.record("Expected the run to fail, but it claimed completion")
            }
        }
        return message
    }
}
