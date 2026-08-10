import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import Testing
@testable import LibraryFeature

// MARK: - Tests

@Suite("Downloads are honest about what is on the device")
@MainActor
struct DownloadHonestStateTests {

    private static let bookId = "honest-book"
    private static let accountA = "account-a"

    // MARK: - 1. Bytes on disk, not intent

    @Test("an evicted audio file demotes the download instead of claiming it is offline")
    func evictedFileIsNotReportedAsDownloaded() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-honest-evicted")
        try await harness.runDownloadToCompletion()

        #expect(await harness.manager.isDownloaded(bookId: Self.bookId, userId: Self.accountA))
        #expect(await harness.manager.downloadedBooks(userId: Self.accountA).count == 1)

        // The OS purged the audio payload; the durable record still says "downloaded".
        try harness.resources.downloadFileStore.remove(
            named: CachedDownloadedSegment.fileStoreKey(segmentId: DownloadHarness.segmentId)
        )

        let stillClaimsOffline = await harness.manager.isDownloaded(
            bookId: Self.bookId, userId: Self.accountA
        )
        #expect(stillClaimsOffline == false)
        #expect(await harness.manager.downloadedBooks(userId: Self.accountA).isEmpty)
    }

    // MARK: - 2. Interruption never leaves a stuck row

    @Test("a download interrupted by app kill reads as resumable, never stuck downloading")
    func interruptedDownloadIsResumableAfterRelaunch() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-honest-interrupted")
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        // The app was killed mid-transfer: the row still says `.downloading` and
        // nothing is running that could ever finish it.
        try await bg.upsertBookDownload(
            bookId: Self.bookId, userId: Self.accountA, title: "Honest Book", chapterCount: 1
        )

        let availability = await harness.manager.downloadAvailability(
            bookId: Self.bookId, userId: Self.accountA
        )
        #expect(availability == .interrupted(fraction: 0))
        #expect(DownloadButtonState(availability) == .paused(fraction: 0))
        #expect(await harness.manager.isDownloaded(bookId: Self.bookId, userId: Self.accountA) == false)
    }

    @Test("resuming an interrupted download refetches only what is missing")
    func resumeDoesNotRestartFromZero() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-honest-resume")
        try await harness.runDownloadToCompletion()
        #expect(await harness.segmentDownloader.downloadCount == 1)

        // Kill mid-run: the record reopens as a transfer that never finished.
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        try await bg.upsertBookDownload(
            bookId: Self.bookId, userId: Self.accountA, title: "Honest Book", chapterCount: 1
        )

        try await harness.runDownloadToCompletion()
        #expect(await harness.segmentDownloader.downloadCount == 1)
        #expect(await harness.manager.isDownloaded(bookId: Self.bookId, userId: Self.accountA))
    }

    @Test("a download whose audio never landed is never marked complete")
    func incompleteTransferIsNotClaimedComplete() async throws {
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-honest-incomplete",
            segmentDownloader: WritingSegmentDownloader(byteCount: 0, writesFile: false)
        )

        var failure: String?
        for await event in await harness.manager.downloadBook(
            bookId: Self.bookId, userId: Self.accountA
        ) {
            if case .failed(let message) = event.phase { failure = message }
            if case .complete = event.phase {
                Issue.record("Claimed complete with no audio on the device")
            }
        }

        #expect(failure != nil)
        #expect(await harness.manager.isDownloaded(bookId: Self.bookId, userId: Self.accountA) == false)
    }

    // MARK: - 3. Storage truth

    @Test("reported storage equals what deleting actually reclaims")
    func reportedStorageMatchesReclaimedBytes() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-honest-storage")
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
            CachedDownloadedSegment.fileStoreKey(segmentId: DownloadHarness.segmentId)
        ) == false)
    }

    @Test("a retried download does not inflate reported storage")
    func retryDoesNotDoubleCountStorage() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-honest-retry")
        try await harness.runDownloadToCompletion()
        let afterFirstRun = await harness.manager.totalUsedBytes(userId: Self.accountA)

        try await harness.runDownloadToCompletion()
        let afterSecondRun = await harness.manager.totalUsedBytes(userId: Self.accountA)

        #expect(afterSecondRun == afterFirstRun)
    }

    @Test("deleting all downloads also reclaims interrupted ones")
    func deleteAllReclaimsPartialDownloads() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-honest-delete-all")
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        try await bg.upsertBookDownload(
            bookId: Self.bookId, userId: Self.accountA, title: "Honest Book", chapterCount: 2
        )
        try await bg.insertDownloadedSegment(
            segmentId: DownloadHarness.segmentId,
            bookId: Self.bookId,
            chapterNumber: 1,
            userId: Self.accountA,
            fileSize: 4096
        )
        try harness.resources.downloadFileStore.write(
            Data(repeating: 0xAB, count: 4096),
            named: CachedDownloadedSegment.fileStoreKey(segmentId: DownloadHarness.segmentId)
        )

        try await harness.manager.deleteAllBookDownloads(userId: Self.accountA)

        #expect(await harness.manager.totalUsedBytes(userId: Self.accountA) == 0)
        #expect(harness.resources.downloadFileStore.exists(
            CachedDownloadedSegment.fileStoreKey(segmentId: DownloadHarness.segmentId)
        ) == false)
    }

    // MARK: - 5. Concurrency

    @Test("a screen going away never cancels the download it started")
    func observerTeardownDoesNotCancelTheDownload() async throws {
        let operation = BlockingDownloadOperation()
        var started = operation.started.stream.makeAsyncIterator()
        let harness = try await DownloadHarness.make(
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

    @Test("a repeated tap joins the running download instead of restarting it")
    func repeatedTapIsSingleFlight() async throws {
        let operation = BlockingDownloadOperation()
        var started = operation.started.stream.makeAsyncIterator()
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-honest-single-flight",
            operation: { _, _, _ in try await operation.run() }
        )

        let first = await harness.manager.downloadBook(bookId: Self.bookId, userId: Self.accountA)
        _ = await started.next()
        let second = await harness.manager.downloadBook(bookId: Self.bookId, userId: Self.accountA)
        _ = first
        _ = second

        #expect(await harness.manager.lifecycleSnapshotForTesting.activeTaskCount == 1)
        #expect(await harness.manager.startedRunCountForTesting(bookId: Self.bookId) == 1)

        await harness.manager.cancelAll()
    }

    @Test("a transfer that has not reached the manifest yet still reads as queued")
    func liveRunIsVisibleBeforeTheManifestLands() async throws {
        let operation = BlockingDownloadOperation()
        var started = operation.started.stream.makeAsyncIterator()
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-honest-premanifest",
            operation: { _, _, _ in try await operation.run() }
        )

        let stream = await harness.manager.downloadBook(bookId: Self.bookId, userId: Self.accountA)
        _ = await started.next()

        // Nothing durable exists yet — the manifest round trip has not returned —
        // but a transfer this account asked for IS running. A screen re-reading
        // state here must not offer "Download for offline use".
        let availability = await harness.manager.downloadAvailability(
            bookId: Self.bookId, userId: Self.accountA
        )
        #expect(availability == .queued)
        #expect(DownloadButtonState(availability) == .queued)

        await harness.manager.cancelAll()
        var events = stream.makeAsyncIterator()
        while await events.next() != nil {}
    }

    @Test("a re-entered screen shows the running transfer and keeps following it")
    func reenteredScreenFollowsTheRunningTransfer() async throws {
        let operation = StagedDownloadOperation()
        var started = operation.started.stream.makeAsyncIterator()
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-honest-reentry",
            operation: { bookId, _, emit in try await operation.run(bookId: bookId, emit: emit) }
        )
        let stream = await harness.manager.downloadBook(bookId: Self.bookId, userId: Self.accountA)
        _ = await started.next()

        // The screen is re-entered mid-transfer: a brand-new model, no observer,
        // and nothing durable stored yet.
        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: FakeBookDetailRepository(
                manifest: harness.manifest,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: harness.manager,
            accountID: Self.accountA
        )
        await model.refreshDownloadState()
        #expect(model.downloadState == .queued, "a running transfer is not an offer to download")

        operation.release.continuation.yield(())
        operation.release.continuation.finish()
        await waitUntil { model.downloadState == .inProgress(fraction: 0.25) }
        #expect(model.downloadState == .inProgress(fraction: 0.25))

        await harness.manager.cancelAll()
        var events = stream.makeAsyncIterator()
        while await events.next() != nil {}
    }

    @Test("a screen whose earlier observer has ended still follows the next transfer")
    func aFinishedObserverDoesNotFreezeTheRow() async throws {
        let relay = RelayDownloadOperation()
        var reported = relay.secondReported.stream.makeAsyncIterator()
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-honest-frozen-observer",
            operation: { bookId, _, emit in try await relay.run(bookId: bookId, emit: emit) }
        )
        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: FakeBookDetailRepository(
                manifest: harness.manifest,
                state: BookDetailModelTests.inProgressState,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: harness.manager,
            accountID: Self.accountA
        )
        await model.fetch()

        // A first transfer this screen watched, which has since ended. Its
        // observer task is finished but still sits in the model's slot.
        model.startDownload()
        await waitUntil { model.downloadState == .notDownloaded }
        // Wait for that observer to be provably done, so what follows can only
        // be explained by a NEW attachment and not by its trailing re-read.
        await waitUntil { !model.downloadObserver.isLive }
        #expect(model.downloadObserver.isRunning, "the finished observer still occupies the slot")

        // A second transfer is running for this book — started elsewhere, e.g.
        // the library row or the background resume lane.
        let stream = await harness.manager.downloadBook(bookId: Self.bookId, userId: Self.accountA)
        _ = await reported.next()

        await model.refreshDownloadState()
        #expect(model.downloadState == .inProgress(fraction: 0.25))

        relay.release.continuation.yield(())
        relay.release.continuation.finish()
        await waitUntil { model.downloadState == .inProgress(fraction: 0.6) }
        #expect(
            model.downloadState == .inProgress(fraction: 0.6),
            "a screen that read a running transfer once must keep following it, not freeze"
        )

        await harness.manager.cancelAll()
        var events = stream.makeAsyncIterator()
        while await events.next() != nil {}
    }

    @Test("an explicitly cancelled download is never restarted by the background lane")
    func cancelledDownloadIsNotAutoResumed() async throws {
        let gate = GatedDownloadOperation()
        var started = gate.started.stream.makeAsyncIterator()
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-honest-cancel",
            operation: { _, _, _ in try await gate.run() }
        )
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        // Half of a two-chapter book is already on the device.
        try await bg.upsertBookDownload(
            bookId: Self.bookId, userId: Self.accountA, title: "Honest Book", chapterCount: 2
        )
        try await bg.upsertChapter(
            Fixtures.chapterEMHChapter, userId: Self.accountA, bookId: Self.bookId
        )

        let stream = await harness.manager.downloadBook(bookId: Self.bookId, userId: Self.accountA)
        _ = await started.next()
        await harness.manager.cancelDownload(bookId: Self.bookId, userId: Self.accountA)
        var events = stream.makeAsyncIterator()
        while await events.next() != nil {}

        // The user stopped this transfer. That is not the app-kill interruption
        // the OS-scheduled processing lane exists to repair.
        let interrupted = try await bg.interruptedDownloadBookIds(userId: Self.accountA)
        #expect(interrupted.contains(Self.bookId) == false)

        // What already landed is kept, and the row stays resumable on tap.
        let availability = await harness.manager.downloadAvailability(
            bookId: Self.bookId, userId: Self.accountA
        )
        #expect(availability == .interrupted(fraction: 0.5))
        #expect(DownloadButtonState(availability) == .paused(fraction: 0.5))

        await harness.manager.resumeInterruptedDownloads(userId: Self.accountA)
        #expect(
            await harness.manager.startedRunCountForTesting(bookId: Self.bookId) == 1,
            "the background lane must not spend network on a transfer the user stopped"
        )
    }

    @Test("account teardown cancels A's transfers and never attributes them to B")
    func accountTeardownIsolatesDownloads() async throws {
        let operation = BlockingDownloadOperation()
        var started = operation.started.stream.makeAsyncIterator()
        let accountA = try await DownloadHarness.make(
            namespace: "account-v1-honest-switch-a",
            operation: { _, _, _ in try await operation.run() }
        )
        let streamA = await accountA.manager.downloadBook(
            bookId: Self.bookId, userId: Self.accountA
        )
        _ = await started.next()

        await accountA.manager.invalidate()
        var events = streamA.makeAsyncIterator()
        while await events.next() != nil {}

        let accountB = try await DownloadHarness.make(namespace: "account-v1-honest-switch-b")
        #expect(await accountB.manager.downloadedBooks(userId: "account-b").isEmpty)
        #expect(await accountB.manager.totalUsedBytes(userId: "account-b") == 0)
        #expect(await accountA.manager.lifecycleSnapshotForTesting.activeTaskCount == 0)
    }

    // MARK: - 4. Entitlement

    @Test("an unverifiable entitlement never erases offline content and never claims payment is due")
    func unverifiableEntitlementKeepsOfflineTruth() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-honest-entitlement")
        try await harness.runDownloadToCompletion()

        // No entitlement authority could be established, and the private lane
        // failed too: unknown, not unentitled.
        let repo = FakeBookDetailRepository(
            manifest: harness.manifest,
            stateError: .offline,
            entitlement: BookDetailModelTests.proEntitlement(),
            entitlementError: .offline
        )
        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: repo,
            downloadManager: harness.manager,
            accountID: Self.accountA
        )
        var paywallShown = 0
        model.onShowPaywall = { paywallShown += 1 }

        await model.fetch()
        await model.refreshDownloadState()

        #expect(model.downloadState == .downloaded, "content on the device survives an unknown lane")
        #expect(model.primaryAction == .disabled)
        #expect(paywallShown == 0, "an unverifiable entitlement must never claim the user must pay")
        #expect(model.hasAuthoritativeStartedState == false)
    }
}
