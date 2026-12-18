import Foundation
import Persistence
import SwiftData
import Testing
@testable import LibraryFeature

// MARK: - An unreadable segment size is unknown, never a measured 0 (V1-08)
//
// At the base a segment whose size the file system would not report was stored
// as `fileSize: 0` and summed as 0, so the storage screens showed a total that
// left those bytes out and the cap measured the device as emptier than it is.
// The size is now `nil` (schema V9) and a download holding such a segment makes
// the inventory unmeasured: the screens read "unavailable" and the cap answers
// `.unmeasured` and evicts nothing. The file-system read is replaced through
// `DownloadFileSize.readerOverride`, because a file that exists but whose size
// cannot be read cannot be produced portably on disk.

@Suite("Unmeasured download sizes (V1-08)", .serialized)
@MainActor
struct DownloadUnmeasuredSizeTests {
    private static let accountA = "account-a"
    private static let bookId = "unmeasured-book"
    private static let segmentId = "unmeasured-seg-1"

    /// One partial download holding one real segment file whose recorded size is `fileSize`.
    private func makeHarness(namespace: String, fileSize: Int64?) async throws -> DownloadHarness {
        let harness = try await DownloadHarness.make(namespace: namespace)
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        try await bg.upsertBookDownload(bookId: Self.bookId, userId: Self.accountA, title: "Unmeasured", chapterCount: 4)
        try harness.resources.downloadFileStore.write(
            Data(repeating: 0xEE, count: 4_096),
            named: CachedDownloadedSegment.fileStoreKey(segmentId: Self.segmentId)
        )
        try await bg.insertDownloadedSegment(
            segmentId: Self.segmentId, bookId: Self.bookId, chapterNumber: 1, userId: Self.accountA, fileSize: fileSize
        )
        return harness
    }

    @Test("a size unreadable now and unrecorded at landing makes storage unavailable and the cap unmeasured")
    func unknownSizeIsNeverCountedAsZero() async throws {
        let harness = try await makeHarness(namespace: "account-v1-08-unknown", fileSize: nil)
        harness.preferences.downloadStorageLimitGB = 0.000_001

        let (reading, cap) = await DownloadFileSize.$readerOverride.withValue({ _ in nil }) {
            (await harness.manager.readStoredDownloads(userId: Self.accountA),
             await harness.manager.enforceStorageCap(userId: Self.accountA))
        }

        #expect(reading == .unavailable, "an unknown size must not be listed as a measured total")
        #expect(cap == .unmeasured, "the cap must not measure unknown bytes as 0, nor evict on them")
    }

    @Test("a size recorded at landing is used when the file system will not say now")
    func recordedSizeStandsInForAnUnreadableFile() async throws {
        let harness = try await makeHarness(namespace: "account-v1-08-recorded", fileSize: 4_096)

        let reading = await DownloadFileSize.$readerOverride.withValue({ _ in nil }) {
            await harness.manager.readStoredDownloads(userId: Self.accountA)
        }

        guard case .measured(let rows) = reading else {
            Issue.record("a recorded size is a measurement: \(reading)")
            return
        }
        #expect(rows.first { $0.bookId == Self.bookId }?.totalBytes == 4_096)
    }

    @Test("a segment that lands while its size is unreadable is recorded as unknown, not 0")
    func landingWithAnUnreadableSizeRecordsNil() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-08-landing")
        let fileStore = harness.resources.downloadFileStore
        let fileKey = CachedDownloadedSegment.fileStoreKey(segmentId: Self.segmentId)
        try fileStore.write(Data(repeating: 0x01, count: 512), named: fileKey)
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        try await bg.upsertBookDownload(bookId: Self.bookId, userId: Self.accountA, title: "Landing", chapterCount: 1)
        try fileStore.write(
            try JSONEncoder().encode(LandedSegmentMarker(tag: SegmentTaskTag(
                account: Self.accountA, fileKey: fileKey, storageId: Self.segmentId, bookId: Self.bookId, chapterNumber: 1
            ))),
            named: LandedSegmentMarker.prefix + Self.segmentId
        )

        let adopted = try await DownloadFileSize.$readerOverride.withValue({ _ in nil }) {
            try await bg.adoptLandedSegments(userId: Self.accountA, fileStore: fileStore)
        }

        #expect(adopted == 1)
        let row = try await bg.segmentRow(segmentId: Self.segmentId)
        #expect(row != nil)
        #expect(row?.size == nil, "an unreadable size is unknown, never a measured 0")
    }

    @Test("a segment the live download lands while its size is unreadable is recorded as unknown, not 0")
    func liveDownloadWithAnUnreadableSizeRecordsNil() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-08-live")

        try await DownloadFileSize.$readerOverride.withValue({ _ in nil }) {
            try await harness.runDownloadToCompletion()
        }

        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        let row = try await bg.segmentRow(segmentId: DownloadHarness.segmentStorageId)
        #expect(row != nil, "the live download stored its segment")
        #expect(row?.size == nil, "an unreadable size is unknown, never a measured 0")
    }

    @Test("an unreadable offline-plan record makes the plan bytes unknown")
    func unreadablePlanRecordIsUnknown() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fileStore = try FileStore(root: root)
        #expect(DownloadedAudioPlanFile.totalBytes(bookId: Self.bookId, in: fileStore) == 0, "no records: measured none")
        try fileStore.write(Data("{}".utf8), named: DownloadedAudioPlanFile.key(bookId: Self.bookId, chapterNumber: 1))
        #expect(DownloadedAudioPlanFile.totalBytes(bookId: Self.bookId, in: fileStore) == 2)
        let unknown = DownloadFileSize.$readerOverride.withValue({ _ in nil }) {
            DownloadedAudioPlanFile.totalBytes(bookId: Self.bookId, in: fileStore)
        }
        #expect(unknown == nil)
    }
}

private extension BackgroundStore {
    /// The stored size of one segment row: the outer optional is the row, the inner the size.
    func segmentRow(segmentId: String) throws -> (id: String, size: Int64?)? {
        let id = segmentId
        return try modelContext.fetch(
            FetchDescriptor<CachedDownloadedSegment>(predicate: #Predicate { $0.segmentId == id })
        ).first.map { ($0.segmentId, $0.fileSize) }
    }
}
