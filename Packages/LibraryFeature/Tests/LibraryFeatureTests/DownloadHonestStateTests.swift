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
private actor WritingSegmentDownloader: SegmentDownloading {
    nonisolated let sessionIdentifier = "test.honest.segment.session"
    private let byteCount: Int
    private(set) var downloadCount = 0

    init(byteCount: Int = 4096) {
        self.byteCount = byteCount
    }

    func download(from url: URL, to destination: URL) async throws {
        downloadCount += 1
        try Data(repeating: 0xAB, count: byteCount).write(to: destination, options: .atomic)
    }

    func cancelAll() async {}
    func invalidate() async {}
}

/// A download operation that blocks until cancelled — stands in for a transfer
/// that is still in flight when the observing screen goes away.
private struct BlockingDownloadOperation: Sendable {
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

// MARK: - Tests

@Suite("Downloads are honest about what is on the device")
@MainActor
struct DownloadHonestStateTests {

    private static let bookId = "honest-book"
    private static let accountA = "account-a"

    // MARK: - 1. Bytes on disk, not intent

    @Test("an evicted audio file demotes the download instead of claiming it is offline")
    func evictedFileIsNotReportedAsDownloaded() async throws {
        let harness = try await Harness.make(namespace: "account-v1-honest-evicted")
        try await harness.runDownloadToCompletion()

        #expect(await harness.manager.isDownloaded(bookId: Self.bookId, userId: Self.accountA))
        #expect(await harness.manager.downloadedBooks(userId: Self.accountA).count == 1)

        // The OS purged the audio payload; the durable record still says "downloaded".
        try harness.resources.downloadFileStore.remove(
            named: CachedDownloadedSegment.fileStoreKey(segmentId: Harness.segmentId)
        )

        let stillClaimsOffline = await harness.manager.isDownloaded(
            bookId: Self.bookId, userId: Self.accountA
        )
        #expect(stillClaimsOffline == false)
        #expect(await harness.manager.downloadedBooks(userId: Self.accountA).isEmpty)
    }

    // MARK: - 3. Storage truth

    @Test("reported storage equals what deleting actually reclaims")
    func reportedStorageMatchesReclaimedBytes() async throws {
        let harness = try await Harness.make(namespace: "account-v1-honest-storage")
        try await harness.runDownloadToCompletion()

        let reported = await harness.manager.totalUsedBytes(userId: Self.accountA)
        #expect(reported > 0)

        try await harness.manager.deleteBookDownload(bookId: Self.bookId, userId: Self.accountA)

        #expect(await harness.manager.totalUsedBytes(userId: Self.accountA) == 0)
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        // Deleting the download must reclaim the chapter payload it counted,
        // not just the audio files.
        let chapterStillStored = try await bg.isChapterCached(
            bookId: Self.bookId, chapterNumber: harness.chapterNumber, userId: Self.accountA
        )
        #expect(chapterStillStored == false)
        #expect(harness.resources.downloadFileStore.exists(
            CachedDownloadedSegment.fileStoreKey(segmentId: Harness.segmentId)
        ) == false)
    }

    @Test("a retried download does not inflate reported storage")
    func retryDoesNotDoubleCountStorage() async throws {
        let harness = try await Harness.make(namespace: "account-v1-honest-retry")
        try await harness.runDownloadToCompletion()
        let afterFirstRun = await harness.manager.totalUsedBytes(userId: Self.accountA)

        try await harness.runDownloadToCompletion()
        let afterSecondRun = await harness.manager.totalUsedBytes(userId: Self.accountA)

        #expect(afterSecondRun == afterFirstRun)
    }

    @Test("deleting all downloads also reclaims interrupted ones")
    func deleteAllReclaimsPartialDownloads() async throws {
        let harness = try await Harness.make(namespace: "account-v1-honest-delete-all")
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        try await bg.upsertBookDownload(
            bookId: Self.bookId, userId: Self.accountA, title: "Honest Book", chapterCount: 2
        )
        try await bg.insertDownloadedSegment(
            segmentId: Harness.segmentId,
            bookId: Self.bookId,
            chapterNumber: 1,
            userId: Self.accountA,
            fileSize: 4096
        )
        try harness.resources.downloadFileStore.write(
            Data(repeating: 0xAB, count: 4096),
            named: CachedDownloadedSegment.fileStoreKey(segmentId: Harness.segmentId)
        )

        try await harness.manager.deleteAllBookDownloads(userId: Self.accountA)

        #expect(await harness.manager.totalUsedBytes(userId: Self.accountA) == 0)
        #expect(harness.resources.downloadFileStore.exists(
            CachedDownloadedSegment.fileStoreKey(segmentId: Harness.segmentId)
        ) == false)
    }

    // MARK: - 5. Concurrency

    @Test("a screen going away never cancels the download it started")
    func observerTeardownDoesNotCancelTheDownload() async throws {
        let operation = BlockingDownloadOperation()
        var started = operation.started.stream.makeAsyncIterator()
        let harness = try await Harness.make(
            namespace: "account-v1-honest-observer",
            operation: { _, _, _ in try await operation.run() }
        )

        let observer = Task {
            for await _ in await harness.manager.downloadBook(
                bookId: Self.bookId, userId: Self.accountA
            ) {}
        }
        _ = await started.next()

        observer.cancel()
        _ = await observer.value
        for _ in 0..<200 { await Task.yield() }

        let snapshot = await harness.manager.lifecycleSnapshotForTesting
        #expect(snapshot.activeTaskCount == 1)

        await harness.manager.cancelAll()
    }

    // MARK: - Harness

    @MainActor
    private struct Harness {
        static let segmentId = "honest-seg-1"

        let manager: DownloadManager
        let resources: AccountPersistenceResources
        let chapterNumber: Int
        let segmentDownloader: WritingSegmentDownloader

        static func make(
            namespace: String,
            operation: DownloadManager.DownloadOperation? = nil
        ) async throws -> Harness {
            let root = FileManager.default.temporaryDirectory
                .appending(path: "DownloadHonestStateTests-\(UUID().uuidString)")
            let resources = try await InMemoryAccountPersistenceLoader(root: root)
                .load(storageNamespace: namespace)
            let defaults = UserDefaults(suiteName: UUID().uuidString) ?? .standard
            let preferences = AppPreferences(defaults: defaults, keyPrefix: "\(namespace).")
            preferences.downloadOverWifiOnly = false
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
                            url: URL(string: "https://example.invalid/\(segmentId).m4a")!
                        )
                    ]
                )),
                for: "/book/books/\(bookId)/chapters/\(chapter.number)/audio"
            )

            let segmentDownloader = WritingSegmentDownloader()
            let manager = DownloadManager(
                resources: resources,
                apiClient: api,
                preferences: preferences,
                segmentSession: segmentDownloader,
                downloadOperation: operation
            )
            return Harness(
                manager: manager,
                resources: resources,
                chapterNumber: chapter.number,
                segmentDownloader: segmentDownloader
            )
        }

        /// Drives the real orchestration path and returns once the run ends.
        func runDownloadToCompletion() async throws {
            for await event in await manager.downloadBook(
                bookId: DownloadHonestStateTests.bookId,
                userId: DownloadHonestStateTests.accountA
            ) {
                if case .failed(let message) = event.phase {
                    Issue.record("Download failed unexpectedly: \(message)")
                }
            }
        }
    }
}
