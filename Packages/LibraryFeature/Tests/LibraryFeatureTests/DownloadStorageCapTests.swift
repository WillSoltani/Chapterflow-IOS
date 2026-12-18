import CoreKit
import Foundation
import Fixtures
import Models
import Persistence
import SwiftData
import Testing
@testable import LibraryFeature

/// Cap enforcement runs at the tail of a finished transfer and deletes
/// downloads; deleting a download waits for that book's run to wind down. These
/// tests pin the one thing that must never follow from that: a run waiting on
/// itself, which never returns.
///
/// Every wait here is bounded, so a returning deadlock FAILS the suite instead
/// of hanging it.
@Suite("Storage cap enforcement never waits on the run that triggered it")
@MainActor
struct DownloadStorageCapTests {

    private static let bookId = DownloadHarness.bookId
    private static let accountA = DownloadHarness.accountA
    static let olderBookId = "older-book"
    static let olderSegmentId = "older-seg-1"
    static var olderSegmentKey: String { CachedDownloadedSegment.fileStoreKey(segmentId: olderSegmentId) }
    /// One byte: a cap nothing on the device fits under.
    static let oneByteGB = 1.0 / 1_073_741_824

    @Test("a download that pushes storage past the cap still finishes, and eviction reclaims the oldest")
    func capEnforcementAfterCompletionReleasesTheRun() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-cap-self-await")
        try await Self.seedOlderCompletedDownload(harness: harness)

        // A cap nothing can satisfy: eviction walks the entire inventory and
        // reaches the download whose own completion triggered the pass.
        harness.preferences.downloadStorageLimitGB = 1.0 / 1_073_741_824

        let finished = CompletionFlag()
        let run = Task { @MainActor in
            try? await harness.runDownloadToCompletion()
            finished.set()
        }
        await waitUntil(timeout: .seconds(20)) { finished.isSet }
        #expect(
            finished.isSet,
            "the run never returned — cap enforcement waited on the run it was executing inside"
        )
        if finished.isSet { _ = await run.value } else { run.cancel() }

        // Enforcement finishes inside the run, so by the time the stream has
        // closed the reclaim has already happened — no second wait needed.
        let olderSegmentKey = CachedDownloadedSegment.fileStoreKey(segmentId: Self.olderSegmentId)

        // The run task is released, not stranded.
        #expect(await harness.manager.lifecycleSnapshotForTesting.activeTaskCount == 0)

        // Oldest-completed first (by `completedAt`; nothing records last use,
        // so this is not LRU): the earliest-finished download is reclaimed...
        #expect(
            harness.resources.downloadFileStore.exists(olderSegmentKey) == false,
            "the oldest download's bytes were never reclaimed"
        )
        // ...and the book the user just downloaded keeps the completion it was
        // just told about.
        #expect(await harness.manager.isDownloaded(bookId: Self.bookId, userId: Self.accountA))
        let remaining = await harness.manager.downloadedBooks(userId: Self.accountA).map(\.bookId)
        #expect(remaining == [Self.bookId])
    }

    @Test("a delete issued from inside a run does not wait on that same run")
    func deleteFromInsideTheRunDoesNotWaitOnItself() async throws {
        let box = ManagerBox()
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-cap-in-run-delete",
            operation: { bookId, userId, _ in
                await box.deleteOwnDownload(bookId: bookId, userId: userId)
            }
        )
        await box.set(harness.manager)

        let finished = CompletionFlag()
        let run = Task { @MainActor in
            for await _ in await harness.manager.downloadBook(
                bookId: Self.bookId, userId: Self.accountA
            ) {}
            finished.set()
        }
        await waitUntil(timeout: .seconds(20)) { finished.isSet }
        #expect(
            finished.isSet,
            "a delete issued from inside a run waited on that run's own task"
        )
        if finished.isSet { _ = await run.value } else { run.cancel() }
        #expect(await harness.manager.lifecycleSnapshotForTesting.activeTaskCount == 0)
    }

    // MARK: - R. The cap holds at activation and on a limit change (CL-087)

    @Test("activating the account's scope enforces a limit it is already over")
    func activationEnforcesCap() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-cap-activation-\(UUID().uuidString)")
        try await Self.seedOlderCompletedDownload(harness: harness)
        harness.preferences.downloadStorageLimitGB = Self.oneByteGB

        await harness.manager.activateForSession(userId: Self.accountA) { [] }

        #expect(!harness.resources.downloadFileStore.exists(Self.olderSegmentKey), "activation left storage over the limit")
        #expect(await harness.manager.storedDownloads(userId: Self.accountA).isEmpty)
    }

    @Test("lowering the limit reclaims at once and names what it removed")
    func loweringLimitReclaimsImmediately() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-cap-lowered-\(UUID().uuidString)")
        try await Self.seedOlderCompletedDownload(harness: harness)
        harness.preferences.downloadStorageLimitGB = Self.oneByteGB

        let outcome = await harness.manager.storageLimitDidChange(userId: Self.accountA)

        guard case .evicted(let removed) = outcome else {
            Issue.record("expected an eviction, got \(outcome)")
            return
        }
        #expect(removed.map(\.title) == ["Older Book"])
        #expect(!harness.resources.downloadFileStore.exists(Self.olderSegmentKey))
    }

    @Test("a run the device has no room for fails before any segment transfers")
    func insufficientCapacityFailsBeforeTransfer() async throws {
        let downloader = WritingSegmentDownloader()
        // The deployed plan names 2,470,214 bytes of segments per chapter.
        let stack = try await DownloadDeployedPlanTests.makeStack(
            namespace: "account-cap-capacity-\(UUID().uuidString)",
            segmentDownloader: downloader,
            availableCapacity: { 1_000_000 }
        )
        let outcome = await DownloadDeployedPlanTests.run(stack)

        let expected = DownloadError.insufficientStorage(neededBytes: 0, availableBytes: 0).errorDescription ?? ""
        #expect(outcome.failure?.hasPrefix(String(expected.prefix(20))) == true, "failure: \(outcome.failure ?? "none")")
        #expect(!outcome.completed)
        #expect(await downloader.downloadCount == 0, "segments transferred with no room for them")
    }

    // MARK: - S. Eviction never takes the book being listened to (CL-088)

    @Test("eviction never removes the book the audio player holds")
    func evictionNeverRemovesBookHeldByAudioPlayer() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-cap-held-\(UUID().uuidString)")
        try await Self.seedOlderCompletedDownload(harness: harness)
        harness.preferences.downloadStorageLimitGB = Self.oneByteGB

        await harness.manager.activateForSession(userId: Self.accountA) { [Self.olderBookId] }

        #expect(
            harness.resources.downloadFileStore.exists(Self.olderSegmentKey),
            "the book the listener is playing was evicted"
        )
    }

    // MARK: - Store seeding

    /// A complete download that landed long ago, so completion order is unambiguous.
    static func seedOlderCompletedDownload(harness: DownloadHarness) async throws {
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        try await bg.upsertBookDownload(
            bookId: olderBookId, userId: accountA, title: "Older Book", chapterCount: 1
        )
        try await bg.upsertChapter(
            Fixtures.chapterEMHChapter, userId: accountA, bookId: olderBookId
        )
        try await bg.insertDownloadedSegment(
            segmentId: olderSegmentId,
            bookId: olderBookId,
            chapterNumber: Fixtures.chapterEMHChapter.number,
            userId: accountA,
            fileSize: 4096
        )
        try harness.resources.downloadFileStore.write(
            Data(repeating: 0xCD, count: 4096),
            named: CachedDownloadedSegment.fileStoreKey(segmentId: olderSegmentId)
        )
        try await bg.markDownloadComplete(bookId: olderBookId, userId: accountA)

        let context = ModelContext(harness.resources.controller.container)
        let rowId = CachedBookDownload.makeRowId(userId: accountA, bookId: olderBookId)
        let record = try #require(
            try context.fetch(
                FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
            ).first
        )
        record.completedAt = Date(timeIntervalSince1970: 0)
        try context.save()
    }
}

// MARK: - T. Measured versus unavailable (CL-089)

@Suite("Download inventory — measured, or said to be unavailable")
@MainActor
struct DownloadInventoryHonestyTests {

    private struct StoreFault: Error {}

    @Test("a store that cannot be read reports unavailable, never an empty inventory")
    func reconcileFailureReportsUnavailableNotEmpty() async throws {
        let harness = try await DownloadHarness.make(namespace: "inventory-fault-\(UUID().uuidString)")
        try await harness.runDownloadToCompletion()
        guard case .measured(let rows) = await harness.manager.readStoredDownloads(userId: DownloadHarness.accountA)
        else { Issue.record("control: a readable store must be measured"); return }
        #expect(rows.count == 1)

        await harness.manager.failInventoryReadsForTesting(with: StoreFault())
        #expect(await harness.manager.readStoredDownloads(userId: DownloadHarness.accountA) == .unavailable)
        #expect(
            await harness.manager.downloadAvailability(bookId: DownloadHarness.bookId, userId: DownloadHarness.accountA)
                == .unavailable
        )
        // The audio player is told the owner cannot rule the download out.
        #expect(await harness.manager.couldHoldDownload(bookId: DownloadHarness.bookId, userId: DownloadHarness.accountA))
        // Nothing is evicted on a number nobody measured.
        harness.preferences.downloadStorageLimitGB = DownloadStorageCapTests.oneByteGB
        #expect(await harness.manager.storageLimitDidChange(userId: DownloadHarness.accountA) == .unmeasured)
    }

    @Test("a paused manager reports unavailable, and Book Detail offers no download")
    func pausedManagerReportsUnavailable() async throws {
        let harness = try await DownloadHarness.make(namespace: "inventory-paused-\(UUID().uuidString)")
        try await harness.runDownloadToCompletion()
        await harness.manager.pause()

        #expect(await harness.manager.readStoredDownloads(userId: DownloadHarness.accountA) == .unavailable)
        #expect(
            await harness.manager.downloadAvailability(bookId: DownloadHarness.bookId, userId: DownloadHarness.accountA)
                == .unavailable
        )

        let model = BookDetailModel(
            bookId: DownloadHarness.bookId,
            repository: FakeBookDetailRepository(
                manifest: harness.manifest,
                state: BookDetailModelTests.inProgressState,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: harness.manager,
            accountID: DownloadHarness.accountA
        )
        await model.refreshDownloadState()
        #expect(model.downloadState == .unavailable, "an unread download was shown as \(model.downloadState)")
    }
}

// MARK: - O. Background completions are kept and the system handler released once (CL-023)

@Suite("Download background events")
@MainActor
struct DownloadBackgroundEventsTests {

    private final class Counter: @unchecked Sendable {
        var value = 0
    }

    private static func finishedTask(tag: SegmentTaskTag) -> URLSessionDownloadTask {
        let task = URLSession(configuration: .ephemeral).downloadTask(with: URL(string: "https://example.invalid/s.mp3")!)
        task.taskDescription = tag.encoded
        return task
    }

    private static func temporaryFile(bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "landed-\(UUID().uuidString)")
        try Data(repeating: 0xEE, count: bytes).write(to: url)
        return url
    }

    @Test("a segment that finishes after its run is gone is stored and counted, not dropped")
    func unmatchedFinishedTaskIsStoredNotDropped() async throws {
        let harness = try await DownloadHarness.make(namespace: "bg-landed-\(UUID().uuidString)")
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        try await bg.upsertBookDownload(
            bookId: DownloadHarness.bookId, userId: DownloadHarness.accountA, title: "Honest Book", chapterCount: 1
        )
        let session = SegmentDownloadSession(
            accountNamespace: "bg-landed", configurationFactory: { _ in .ephemeral },
            landingStore: harness.resources.downloadFileStore
        )
        let tag = SegmentTaskTag(
            account: session.sessionIdentifier, fileKey: DownloadHarness.segmentFileKey,
            storageId: DownloadHarness.segmentStorageId, bookId: DownloadHarness.bookId, chapterNumber: 1
        )

        // No transfer is waiting for this task: the process that started it is gone.
        session.urlSession(
            URLSession.shared, downloadTask: Self.finishedTask(tag: tag),
            didFinishDownloadingTo: try Self.temporaryFile(bytes: 4096)
        )

        #expect(harness.resources.downloadFileStore.exists(DownloadHarness.segmentFileKey), "the finished file was dropped")
        guard case .measured(let rows) = await harness.manager.readStoredDownloads(userId: DownloadHarness.accountA)
        else { Issue.record("the inventory could not be read"); return }
        #expect(rows.first?.totalBytes ?? 0 >= 4096, "the next inventory read did not count the landed segment")
        let recorded = try await bg.presentSegmentIds(
            bookId: DownloadHarness.bookId, userId: DownloadHarness.accountA, fileStore: harness.resources.downloadFileStore
        )
        #expect(recorded == [DownloadHarness.segmentStorageId])
    }

    @Test("the system's handler is called once, after the session finishes its events")
    func completionHandlerCalledExactlyOnceAfterFinishEvents() async throws {
        let store = BackgroundURLSessionEvents(safetyDeadline: .seconds(120))
        let session = SegmentDownloadSession(
            accountNamespace: "bg-events-\(UUID().uuidString)", configurationFactory: { _ in .ephemeral }
        )
        let calls = Counter()
        store.deliver(identifier: session.sessionIdentifier) { calls.value += 1 }
        store.register(identifier: session.sessionIdentifier) { session.attachBackgroundEvents($0) }
        #expect(calls.value == 0, "released before the session's events were delivered")

        session.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        #expect(calls.value == 1)
        session.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)
        await session.invalidate()
        #expect(calls.value == 1, "the handler was called \(calls.value) times")
    }

    @Test("another account's events are never stored here, and their handler is still released")
    func inactiveAccountIdentifierNeverStoresIntoActiveAccount() async throws {
        let store = BackgroundURLSessionEvents(safetyDeadline: .seconds(120))
        let root = FileManager.default.temporaryDirectory.appending(path: "bg-a-\(UUID().uuidString)")
        let storeA = try FileStore(root: root)
        let sessionA = SegmentDownloadSession(
            accountNamespace: "account-a-\(UUID().uuidString)", configurationFactory: { _ in .ephemeral },
            landingStore: storeA
        )
        let identifierB = SegmentDownloadSession.sessionIdentifier(accountNamespace: "account-b-\(UUID().uuidString)")

        let callsB = Counter()
        store.deliver(identifier: identifierB) { callsB.value += 1 }
        store.register(identifier: sessionA.sessionIdentifier) { sessionA.attachBackgroundEvents($0) }
        #expect(callsB.value == 1, "an inactive account's handler was never released")
        #expect(store.pendingCountForTesting == 0)

        // A task that names account B reaching A's session stores nothing in A.
        let tagB = SegmentTaskTag(account: identifierB, fileKey: "seg_b", storageId: "obj_b", bookId: "b", chapterNumber: 1)
        sessionA.urlSession(
            URLSession.shared, downloadTask: Self.finishedTask(tag: tagB),
            didFinishDownloadingTo: try Self.temporaryFile(bytes: 128)
        )
        #expect(!storeA.exists("seg_b"))
        #expect(!storeA.exists(LandedSegmentMarker.key(storageId: "obj_b")))
        await sessionA.invalidate()
    }
}

// MARK: - W. The browse cache is pruned, user work never is (CL-136)

@Suite("Browse-cache prune (CL-136)")
@MainActor
struct OfflineCachePruneTests {

    private static let accountA = DownloadHarness.accountA
    private static let browsed = "browsed-book"
    private static let fresh = "fresh-book"
    private static let listening = "listening-book"

    @Test("activation prunes stale browse rows, never downloads, answered quizzes, user work or the held book")
    func prunesStaleBrowseRowsButNeverDownloadsOrUserWork() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-prune-\(UUID().uuidString)")
        try await DownloadStorageCapTests.seedOlderCompletedDownload(harness: harness)
        let context = ModelContext(harness.resources.controller.container)
        let stale = Date().addingTimeInterval(-(BrowseCachePrune.timeToLive + 86_400))
        let recent = Date().addingTimeInterval(-86_400)
        let uid = Self.accountA

        func chapter(_ book: String, _ number: Int, _ at: Date) -> CachedChapter {
            CachedChapter(
                rowId: CachedChapter.makeRowId(userId: uid, bookId: book, number: number),
                userId: uid, bookId: book, number: number, dataJSON: "{}", cachedAt: at
            )
        }
        func quiz(_ book: String, _ number: Int, _ status: QuizCacheStatus) -> CachedQuizState {
            CachedQuizState(
                rowId: CachedQuizState.makeRowId(userId: uid, bookId: book, chapterNumber: number),
                userId: uid, bookId: book, chapterNumber: number, dataJSON: "{}",
                statusRaw: status.rawValue, cachedAt: stale
            )
        }
        // Browsed, never downloaded, cached long ago: all three kinds go.
        context.insert(chapter(Self.browsed, 1, stale))
        context.insert(CachedManifest(
            rowId: CachedManifest.makeRowId(userId: uid, bookId: Self.browsed),
            userId: uid, bookId: Self.browsed, dataJSON: "{}", cachedAt: stale
        ))
        context.insert(quiz(Self.browsed, 1, .ready))
        // The same book's answered quiz is user work waiting for the server.
        context.insert(quiz(Self.browsed, 2, .draftPendingOnline))
        // Cached inside the time to live, and the book the player holds.
        context.insert(chapter(Self.fresh, 1, recent))
        context.insert(chapter(Self.listening, 1, stale))
        // User work on the pruned book, all of it old.
        context.insert(CachedHighlight(
            rowId: "\(uid):h1", userId: uid, bookId: Self.browsed, entryId: "h1", dataJSON: "{}", cachedAt: stale
        ))
        context.insert(CachedNotebookEntry(
            rowId: "\(uid):n1", userId: uid, bookId: Self.browsed, entryId: "n1", typeRaw: "note",
            dataJSON: "{}", cachedAt: stale
        ))
        context.insert(PendingMutation(userId: uid, kindRaw: "notebook", payloadJSON: "{}", createdAt: stale))
        // The downloaded book's chapter is as old as the browsed one.
        let downloadedRow = CachedChapter.makeRowId(
            userId: uid, bookId: DownloadStorageCapTests.olderBookId, number: Fixtures.chapterEMHChapter.number
        )
        let downloadedChapter = try #require(try context.fetch(
            FetchDescriptor<CachedChapter>(predicate: #Predicate { $0.rowId == downloadedRow })
        ).first)
        downloadedChapter.cachedAt = stale
        try context.save()

        await harness.manager.activateForSession(userId: uid) { [Self.listening] }

        let check = ModelContext(harness.resources.controller.container)
        let chapterBooks = Set(try check.fetch(FetchDescriptor<CachedChapter>()).map(\.bookId))
        #expect(chapterBooks == [Self.fresh, Self.listening, DownloadStorageCapTests.olderBookId])
        let manifestBooks = try check.fetch(FetchDescriptor<CachedManifest>()).map(\.bookId)
        #expect(!manifestBooks.contains(Self.browsed), "a stale browse manifest survived")
        let quizzes = try check.fetch(FetchDescriptor<CachedQuizState>())
        #expect(quizzes.map(\.chapterNumber) == [2], "the prune took an answered quiz or left a stale one")
        #expect(try check.fetchCount(FetchDescriptor<CachedHighlight>()) == 1)
        #expect(try check.fetchCount(FetchDescriptor<CachedNotebookEntry>()) == 1)
        #expect(try check.fetchCount(FetchDescriptor<PendingMutation>()) == 1)
        #expect(await harness.manager.isDownloaded(
            bookId: DownloadStorageCapTests.olderBookId, userId: uid
        ), "the prune touched a downloaded book")
    }
}
