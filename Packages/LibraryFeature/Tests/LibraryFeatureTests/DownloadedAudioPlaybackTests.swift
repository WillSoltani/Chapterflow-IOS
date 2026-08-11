import AIFeature
import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import Testing
@testable import LibraryFeature

// WP-AUDIO-02 — the canonical offline flow, through the real producer.
//
// The claim the durable listening outbox is documented with is "a commute
// played from a downloaded chapter with the radio off". Every other test of it
// seeds a repository double whose `downloadedPlan` was handed to its
// constructor, which encodes the requirement instead of exercising it. Nothing
// covered the production wiring: the user downloads a book from the Downloads
// UI, goes into airplane mode, and taps Listen.
//
// It did not work. The plan a chapter needs to start — the order, the roles, the
// durations, none of which may be invented — was written only as a side effect
// of a successful LIVE plan fetch, so a device holding every audio byte still
// had to reach the server first. This suite drives the real `DownloadManager`
// run and then asks the real `LiveAudioRepository`, over the same store, with a
// transport that cannot reach anything.

@Suite("A downloaded book plays with the radio off")
@MainActor
struct DownloadedAudioPlaybackTests {

    private static let bookId = DownloadHarness.bookId
    private static let accountA = DownloadHarness.accountA

    /// A transport in airplane mode: every request fails.
    private struct UnreachableAPIClient: APIClientProtocol {
        func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
            throw URLError(.notConnectedToInternet)
        }
    }

    @Test("a book downloaded from the Downloads screen starts with no network")
    func downloadedBookStartsOffline() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-audio-offline")
        try await harness.runDownloadToCompletion()

        // Airplane mode. Nothing this repository can do will reach the server.
        let repository = LiveAudioRepository(
            client: UnreachableAPIClient(),
            downloadStore: harness.resources.downloadFileStore
        )
        let plan = try #require(
            repository.downloadedPlan(bookId: Self.bookId, chapterNumber: harness.chapterNumber),
            "every audio byte is on the device; the chapter must be playable without a link"
        )

        #expect(plan.bookId == Self.bookId)
        #expect(plan.chapterNumber == harness.chapterNumber)
        #expect(plan.segments.map(\.segmentId) == [DownloadHarness.segmentId])
        // Playback resolves against files, never a presigned URL kept from an
        // earlier session — `Endpoints.getAudioPlanFreshURLs` forbids exactly
        // that, and one kept this long is expired.
        for segment in plan.segments {
            #expect(segment.url.isFileURL)
            #expect(FileManager.default.fileExists(atPath: segment.url.path))
        }

        // And the player takes that path. Loading succeeds at all only because
        // no fetch was attempted: every request this transport makes throws.
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let model = AudioPlayerModel(
            player: AudioPlayer(repository: repository),
            preferences: AppPreferences(defaults: defaults, keyPrefix: "audio-offline.")
        )
        await model.play(bookId: Self.bookId, chapterNumber: harness.chapterNumber)
        #expect(model.phase.isFailure == false)
        // The badge the listener reads, backed by a real download.
        #expect(model.isDownloaded)
        await model.stopForSessionBoundary()
    }

    @Test("a chapter whose bytes were never downloaded is not claimed offline")
    func undownloadedChapterIsNotClaimed() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-audio-not-downloaded")
        try await harness.runDownloadToCompletion()

        let repository = LiveAudioRepository(
            client: UnreachableAPIClient(),
            downloadStore: harness.resources.downloadFileStore
        )
        // A chapter this book's run never covered.
        #expect(repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 99) == nil)
        // Another book entirely.
        #expect(repository.downloadedPlan(bookId: "some-other-book", chapterNumber: 1) == nil)

        // And a segment evicted from under a real download retracts the claim:
        // a partial download is not a download (AGENTS §15).
        try harness.resources.downloadFileStore.remove(
            named: CachedDownloadedSegment.fileStoreKey(segmentId: DownloadHarness.segmentId)
        )
        #expect(
            repository.downloadedPlan(bookId: Self.bookId, chapterNumber: harness.chapterNumber)
                == nil
        )
    }

    @Test("the plan a download writes is counted and reclaimed with it")
    func planRecordsAreCountedAndReclaimed() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-audio-reclaim")
        try await harness.runDownloadToCompletion()
        let store = harness.resources.downloadFileStore

        let records = DownloadedAudioPlanStore.fileNames(bookId: Self.bookId, in: store)
        #expect(records.count == 1)
        let recordBytes = DownloadedAudioPlanStore.storedBytes(bookId: Self.bookId, in: store)
        #expect(recordBytes > 0)

        // The Settings storage figure has to include them, or "delete" reclaims
        // more than the screen ever admitted was there.
        let reported = await harness.manager.totalUsedBytes(userId: Self.accountA)
        #expect(reported >= recordBytes)

        // Deleting the download reclaims them. These bytes have no durable row
        // behind them, so if this pass misses them no surface can ever free them.
        try await harness.manager.deleteBookDownload(
            bookId: Self.bookId, userId: Self.accountA
        )
        #expect(DownloadedAudioPlanStore.fileNames(bookId: Self.bookId, in: store).isEmpty)

        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: store.root.path))
            ?? []
        #expect(
            leftovers.contains { $0.hasPrefix(DownloadedAudioPlanStore.fileNamePrefix) } == false,
            "a deleted download must leave nothing behind that no surface can reclaim"
        )

        // The chapter is no longer playable offline, which is the honest answer
        // once its bytes are gone.
        let repository = LiveAudioRepository(
            client: UnreachableAPIClient(),
            downloadStore: store
        )
        #expect(
            repository.downloadedPlan(bookId: Self.bookId, chapterNumber: harness.chapterNumber)
                == nil
        )
    }
}
