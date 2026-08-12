import Foundation
import Persistence
import Testing
@testable import LibraryFeature

// MARK: - The storage screens' one-pass identity (WP-PERF-01)
//
// `SettingsModel.loadDownloads` and `DownloadsSettingsModel.load` read the
// download inventory ONCE and sum the rows they listed, instead of paying a
// second full on-disk re-derivation for `totalUsedBytes` (budget P-3). That is
// only correct because of an UNSTATED COUPLING between two
// `DownloadInfoProviding` methods:
//
//   * `storedDownloads` lists `status == .downloaded || totalBytes > 0`
//   * `totalUsedBytes`  sums EVERY record
//
// so a record the list omits contributes nothing to the total. Narrow
// `storedDownloads` to `status == .downloaded` — a change its own doc-comment
// openly debates — and the storage screen silently stops reporting the bytes
// held by every partial and failed transfer. Before the one-pass change that
// drift would at least have shown as `total > sum(rows)`; summing the rows
// makes it invisible by construction, which is the opposite of AGENTS §15.
//
// The suite below exercises the REAL pair on a real `DownloadManager` over a
// real store and file store, so the coupling is a tested invariant rather than
// a comment. A test that restates the list predicate locally cannot do this:
// it asserts an expression equals itself.

@Suite("Storage totals and storage rows describe the same bytes")
@MainActor
struct DownloadStorageTotalTests {

    private static let accountA = "account-a"
    private static let partialBookId = "partial-book"
    private static let refusedBookId = "refused-book"

    /// A fixture holding all three shapes at once: a finished download, a
    /// partial transfer that owns bytes but is not `.downloaded`, and a refusal
    /// that failed before it wrote anything.
    @Test("listed downloads account for every stored byte")
    func listedDownloadsAccountForEveryStoredByte() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-storage-total")
        try await harness.runDownloadToCompletion()
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)

        // A transfer that stopped part-way: real bytes on the device, status
        // not `.downloaded`.
        try await bg.upsertBookDownload(
            bookId: Self.partialBookId,
            userId: Self.accountA,
            title: "Half A Book",
            chapterCount: 4
        )
        let partialSegmentId = "partial-seg-1"
        try harness.resources.downloadFileStore.write(
            Data(repeating: 0xAB, count: 4_096),
            named: CachedDownloadedSegment.fileStoreKey(segmentId: partialSegmentId)
        )
        try await bg.insertDownloadedSegment(
            segmentId: partialSegmentId,
            bookId: Self.partialBookId,
            chapterNumber: 1,
            userId: Self.accountA,
            fileSize: 4_096
        )

        // A refusal that never wrote a byte: a record, no storage.
        try await bg.markDownloadFailed(
            bookId: Self.refusedBookId,
            userId: Self.accountA,
            message: "Downloads are set to Wi-Fi only."
        )

        let listed = await harness.manager.storedDownloads(userId: Self.accountA)
        let total = await harness.manager.totalUsedBytes(userId: Self.accountA)
        let listedBytes = listed.reduce(Int64(0)) { $0 + $1.totalBytes }

        // The fixture really does hold all three shapes, so the assertion below
        // is exercised rather than vacuously true.
        let allRecords = try await bg.allDownloadBookIds(userId: Self.accountA)
        #expect(allRecords.count == 3)
        #expect(listed.count == 2, "the byte-free refusal is not a row the user can reclaim")
        #expect(
            listed.contains { $0.bookId == Self.partialBookId },
            "a partial transfer's bytes are on the device and must be listed"
        )
        #expect(listed.contains { $0.bookId == Self.refusedBookId } == false)
        #expect(total > 0)

        #expect(
            listedBytes == total,
            """
            The storage screen lists \(listedBytes) bytes but the device is \
            holding \(total). The screens read the inventory once and sum the \
            rows they listed, so any record `storedDownloads` omits while \
            `totalUsedBytes` still counts is storage the user is never told \
            about and given no control to reclaim.
            """
        )
    }

    /// The same identity with nothing finished at all: only a partial and a
    /// byte-free failure. Narrowing the list to `.downloaded` empties the
    /// screen here while the device still holds bytes, which is the sharpest
    /// form of the drift.
    @Test("a library with only partial transfers still reports its bytes")
    func partialOnlyLibraryStillReportsItsBytes() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-storage-partial")
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)

        try await bg.upsertBookDownload(
            bookId: Self.partialBookId,
            userId: Self.accountA,
            title: "Half A Book",
            chapterCount: 4
        )
        let partialSegmentId = "partial-only-seg-1"
        try harness.resources.downloadFileStore.write(
            Data(repeating: 0xCD, count: 2_048),
            named: CachedDownloadedSegment.fileStoreKey(segmentId: partialSegmentId)
        )
        try await bg.insertDownloadedSegment(
            segmentId: partialSegmentId,
            bookId: Self.partialBookId,
            chapterNumber: 1,
            userId: Self.accountA,
            fileSize: 2_048
        )
        try await bg.markDownloadFailed(
            bookId: Self.refusedBookId,
            userId: Self.accountA,
            message: "Downloads are set to Wi-Fi only."
        )

        let listed = await harness.manager.storedDownloads(userId: Self.accountA)
        let total = await harness.manager.totalUsedBytes(userId: Self.accountA)

        #expect(total >= 2_048)
        #expect(listed.map(\.bookId) == [Self.partialBookId])
        #expect(listed.reduce(Int64(0)) { $0 + $1.totalBytes } == total)
    }
}
