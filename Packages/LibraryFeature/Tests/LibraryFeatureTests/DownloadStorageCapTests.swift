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
    private static let olderBookId = "older-book"
    private static let olderSegmentId = "older-seg-1"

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

        // LRU: the oldest completed download is what the cap reclaims...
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

    // MARK: - Store seeding

    /// A complete download that landed long ago, so LRU order is unambiguous.
    private static func seedOlderCompletedDownload(harness: DownloadHarness) async throws {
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
