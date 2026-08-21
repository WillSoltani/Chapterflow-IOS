import AIFeature
import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import Testing
@testable import LibraryFeature

// MARK: - WP-AUDIO-OFFLINE-01 — a downloaded chapter has to play offline
//
// The gap this suite exists for (drift ledger: audio-plan.get
// [offline_playback]): `DownloadManager` puts every audio segment of a book on
// the device, and `AudioPlayer.loadChapter` then fetched the plan over the
// network anyway — so the listener who downloaded a book, boarded a plane and
// tapped Listen got "You're offline" over bytes that were already on their
// phone.
//
// The whole path is exercised end to end and with NOTHING stubbed in between:
// the real `DownloadManager` transfer writes the segments and the plan record,
// the real read-only store rebuilds the plan from what is on disk, and the real
// `AudioPlayer` plays it through a live `AVQueuePlayer` while every network call
// throws `URLError(.notConnectedToInternet)`.

@MainActor
@Suite("Offline audio playback")
struct OfflineAudioPlaybackTests {

    @Test("a downloaded chapter plays with the network refused")
    func downloadedChapterPlaysOffline() async throws {
        let harness = try await OfflineAudioHarness.make(namespace: "offline-plays")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        // From here the device is offline: every plan fetch throws.
        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: harness.chapterNumber)

        // The actor announces the loaded plan through its `AsyncStream`, so the
        // model sees it a beat later. The wait is BOUNDED and its result is
        // asserted: a gate that gave up quietly would pass a player that never
        // loaded anything.
        #expect(await OfflineAudioHarness.awaitPlan(model))
        #expect(model.phase == .ready)
        #expect(model.plan?.segments.count == OfflineAudioHarness.segmentIds.count)
        #expect(model.plan?.segments.map(\.segmentId) == OfflineAudioHarness.segmentIds)
        // Every segment comes off this device, and the badge says so.
        #expect(model.plan?.segments.allSatisfy { $0.url.isFileURL } == true)
        #expect(model.playbackSource == .download)
        // Real audio, really playing — not merely a plan that resolved.
        #expect(await OfflineAudioHarness.awaitTrue { model.isPlaying })
        #expect(await OfflineAudioHarness.awaitRate(1, on: model.player))

        await model.stopForSessionBoundary()
    }

    @Test("a chapter that was never downloaded says so instead of just 'offline'")
    func undownloadedChapterNamesTheRemedy() async throws {
        let harness = try await OfflineAudioHarness.make(namespace: "offline-none")
        defer { harness.cleanUp() }
        // Nothing downloaded at all.

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: harness.chapterNumber)

        #expect(model.phase == .offlineNotDownloaded)
        #expect(model.phase.statusMessage?.lowercased().contains("download") == true)
        #expect(model.canRetryPlayback)

        await model.stopForSessionBoundary()
    }

    @Test("a partly evicted chapter is never called playable offline")
    func partiallyEvictedChapterIsNotPlayable() async throws {
        let harness = try await OfflineAudioHarness.make(namespace: "offline-partial")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        // One segment file goes away — an eviction, or a purge under storage
        // pressure. The plan record still names it.
        harness.removeSegmentFile(OfflineAudioHarness.segmentIds[1])

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: harness.chapterNumber)

        // Not started at all: half a chapter that stops mid-sentence would be a
        // worse answer than a refusal that says what happened.
        #expect(model.plan == nil)
        #expect(model.phase == .offlineIncompleteDownload)
        #expect(model.phase.statusMessage != AudioPlayerPhase.offlineNotDownloaded.statusMessage)

        await model.stopForSessionBoundary()
    }

    @Test("with no download owner to ask, nothing is claimed about downloads")
    func undeterminedAvailabilityPromisesNothing() async throws {
        let harness = try await OfflineAudioHarness.make(namespace: "offline-unknown")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        // The book IS downloaded; this player simply has no owner to ask.
        // Reporting "not downloaded" here would send the listener to fetch what
        // they already have (unknown != empty).
        let model = harness.makeOfflinePlayer(withDownloads: false)
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: harness.chapterNumber)

        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.lowercased().contains("download") == false)

        await model.stopForSessionBoundary()
    }

    @Test("the plan records are counted as storage and reclaimed by delete")
    func planRecordsAreCountedAndReclaimed() async throws {
        // WP-DL-02's invariant, applied to the bytes this package adds: every
        // stored byte is counted and every counted byte is reclaimable. A plan
        // record no inventory saw and no delete removed would be exactly the
        // defect that got the first attempt at offline playback reduced out.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-bytes")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        let recordKeys = harness.planRecordKeys()
        #expect(recordKeys.count == 1)
        let recordBytes = DownloadedAudioPlanFile.totalBytes(
            bookId: OfflineAudioHarness.bookId, in: harness.resources.downloadFileStore
        )
        #expect(recordBytes > 0)

        let total = await harness.manager.totalUsedBytes(userId: OfflineAudioHarness.accountA)
        let segmentBytes = harness.segmentFileBytes()
        #expect(total >= segmentBytes + recordBytes)

        try await harness.manager.deleteBookDownload(
            bookId: OfflineAudioHarness.bookId, userId: OfflineAudioHarness.accountA
        )

        #expect(harness.planRecordKeys().isEmpty)
        #expect(await harness.manager.totalUsedBytes(userId: OfflineAudioHarness.accountA) == 0)

        // And the chapter stops claiming it can be played offline.
        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: harness.chapterNumber)
        #expect(model.phase == .offlineNotDownloaded)
        await model.stopForSessionBoundary()
    }

    @Test("a segment two chapters file under one name is never played as either")
    func contestedSegmentIsNeverPlayed() async throws {
        // The download store files a segment under "audio_<segmentId>" and
        // nothing else, and the DEPLOYED backend gives a book's chapters the
        // same body segment ids over per-chapter storage keys ("summary",
        // "takeaways", "recap" — audio-narration-core.ts:283,298,305 at backend
        // ef6f6a7ee). One file, two chapters' audio, last writer wins. Playing
        // it would narrate the WRONG CHAPTER, which is worse than the silence
        // this package removes, so the reader refuses.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-contested")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        // A second chapter files the SAME ids over different source objects.
        harness.writePlanRecord(
            chapterNumber: harness.chapterNumber + 1, sourceSuffix: "-other-chapter"
        )

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: harness.chapterNumber)

        #expect(model.plan == nil)
        #expect(model.isPlaying == false)
        // And it promises the listener nothing: the store was asked and could
        // not say whose bytes those are, so nothing may claim they are missing
        // or tell anyone to download what they may already have.
        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.lowercased().contains("download") == false)

        await model.stopForSessionBoundary()
    }

    @Test("a clip genuinely shared between chapters still plays")
    func uncontestedSharedSegmentStillPlays() async throws {
        // The refusal above must key on the AUDIO, not on the name being reused:
        // a greeting really is one object for every chapter, and refusing it
        // would make the rule punish correct sharing.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-shared")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        harness.writePlanRecord(chapterNumber: harness.chapterNumber + 1, sourceSuffix: "")

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: harness.chapterNumber)

        #expect(await OfflineAudioHarness.awaitPlan(model))
        #expect(model.phase == .ready)
        #expect(model.playbackSource == .download)

        await model.stopForSessionBoundary()
    }

    @Test("an interrupted run's leftover plan records are still reclaimable")
    func interruptedLeftoversAreReclaimable() async throws {
        // A record written by a run that never finished has no row anywhere, so
        // it is enumerated from the directory or it is unreachable forever.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-leftover")
        defer { harness.cleanUp() }
        try await harness.downloadBook()
        harness.writeOrphanPlanRecord(chapterNumber: harness.chapterNumber + 7)

        #expect(harness.planRecordKeys().count == 2)

        try await harness.manager.deleteBookDownload(
            bookId: OfflineAudioHarness.bookId, userId: OfflineAudioHarness.accountA
        )

        #expect(harness.planRecordKeys().isEmpty)
    }
}

// MARK: - Harness

/// One account's real download stack plus a player whose network is refused.
@MainActor
struct OfflineAudioHarness {
    static let bookId = "offline-audio-book"
    static let accountA = "account-a"
    static let segmentIds = ["offline-seg-1", "offline-seg-2"]

    let manager: DownloadManager
    let resources: AccountPersistenceResources
    let preferences: AppPreferences
    let chapterNumber: Int
    let root: URL

    static func make(namespace: String) async throws -> OfflineAudioHarness {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "OfflineAudioPlaybackTests-\(UUID().uuidString)")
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
            title: "Offline Audio Book",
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
                bookTitle: "Offline Audio Book",
                coverEmoji: "🎧",
                coverColor: "#3B82F6",
                segments: segmentIds.enumerated().map { index, id in
                    AudioSegment(
                        segmentId: id,
                        kind: index == 0 ? .greeting : .body,
                        // `.wav` because the fake transfer writes real silent
                        // WAV bytes: an offline start has to hand AVFoundation
                        // something it can actually open.
                        url: URL(string: "https://example.invalid/\(id).wav")!,
                        durationSeconds: 2
                    )
                }
            )),
            for: "/book/books/\(bookId)/chapters/\(chapter.number)/audio"
        )

        let manager = DownloadManager(
            resources: resources,
            apiClient: api,
            preferences: preferences,
            segmentSession: SilentAudioSegmentDownloader(),
            downloadOperation: nil,
            isOnWifi: { true }
        )
        return OfflineAudioHarness(
            manager: manager,
            resources: resources,
            preferences: preferences,
            chapterNumber: chapter.number,
            root: root
        )
    }

    func downloadBook() async throws {
        for await event in await manager.downloadBook(bookId: Self.bookId, userId: Self.accountA) {
            if case .failed(let message) = event.phase {
                Issue.record("Download failed unexpectedly: \(message)")
            }
        }
    }

    /// A player that can reach nothing: every plan fetch throws the error a
    /// device out of range produces.
    ///
    /// Wired exactly as `SessionScope` wires production — the real store over
    /// this account's real download file store.
    func makeOfflinePlayer(withDownloads: Bool = true) -> AudioPlayerModel {
        AudioPlayerModel(
            player: AudioPlayer(
                repository: NetworkRefusedAudioRepository(),
                downloadedPlans: withDownloads
                    ? DownloadedAudioPlanStore(fileStore: resources.downloadFileStore)
                    : nil
            ),
            preferences: preferences
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - What is on disk

    func planRecordKeys() -> [String] {
        DownloadedAudioPlanFile.keys(
            bookId: Self.bookId, in: resources.downloadFileStore
        )
    }

    func removeSegmentFile(_ segmentId: String) {
        try? resources.downloadFileStore.remove(
            named: CachedDownloadedSegment.fileStoreKey(segmentId: segmentId)
        )
    }

    func segmentFileBytes() -> Int64 {
        Self.segmentIds.reduce(Int64(0)) { total, id in
            let url = resources.downloadFileStore.url(
                for: CachedDownloadedSegment.fileStoreKey(segmentId: id)
            )
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64
            return total + (size ?? 0)
        }
    }

    /// A record for a chapter whose transfer never finished — no segments, no
    /// durable row, just bytes an earlier run left behind.
    func writeOrphanPlanRecord(chapterNumber: Int) {
        writePlanRecord(
            chapterNumber: chapterNumber,
            segmentIds: ["leftover-seg"],
            sourceSuffix: ""
        )
    }

    /// Another chapter's record, written by the real writer.
    ///
    /// `sourceSuffix` is what decides whether the two chapters name the SAME
    /// audio object under a shared segment id or two different ones — the
    /// difference between a clip that really is shared and a file whose bytes
    /// cannot be attributed to either chapter.
    func writePlanRecord(
        chapterNumber: Int,
        segmentIds: [String] = OfflineAudioHarness.segmentIds,
        sourceSuffix: String
    ) {
        try? DownloadedAudioPlanFile.write(
            AudioNarrationPlan(
                bookId: Self.bookId,
                chapterNumber: chapterNumber,
                chapterTitle: "Chapter \(chapterNumber)",
                bookTitle: "Offline Audio Book",
                coverEmoji: nil,
                coverColor: nil,
                segments: segmentIds.map { id in
                    AudioSegment(
                        segmentId: id,
                        kind: .body,
                        url: URL(string: "https://example.invalid/\(id)\(sourceSuffix).wav")!,
                        durationSeconds: 2
                    )
                }
            ),
            in: resources.downloadFileStore
        )
    }

    /// Waits, bounded, for the plan the actor announced to reach the model.
    ///
    /// ~2 s of wall clock, and the CALLER asserts the result: a gate that
    /// returned quietly after N attempts would let the suite proceed on a false
    /// premise, and one that waited forever would hang a parallel run instead of
    /// failing it.
    static func awaitPlan(_ model: AudioPlayerModel, attempts: Int = 2_000) async -> Bool {
        await awaitTrue(attempts: attempts) { model.plan != nil }
    }

    /// The same bounded wait over any main-actor condition the player reaches
    /// through its stream (`isPlaying` arrives the same way a plan does).
    static func awaitTrue(
        attempts: Int = 2_000,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    /// Waits, bounded, for the live `AVQueuePlayer` to report `rate` — the
    /// evidence that the downloaded files are audio AVFoundation could open.
    static func awaitRate(_ expected: Float, on player: AudioPlayer, attempts: Int = 2_000) async -> Bool {
        for _ in 0..<attempts {
            if await player.currentState.rate == expected { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await player.currentState.rate == expected
    }
}

// MARK: - Doubles

/// A transfer that writes REAL playable audio, so "it plays offline" is a claim
/// about a live `AVQueuePlayer` rather than about a file's existence.
actor SilentAudioSegmentDownloader: SegmentDownloading {
    nonisolated let sessionIdentifier = "test.offline.audio.segment.session"

    func download(from url: URL, to destination: URL) async throws {
        try SilentAudio.write(to: destination, seconds: 2)
    }

    func cancelAll() async {}
    func invalidate() async {}
}

/// Every network call refused, exactly as a device with no connection answers.
private actor NetworkRefusedAudioRepository: AudioRepository {
    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        throw URLError(.notConnectedToInternet)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        throw URLError(.notConnectedToInternet)
    }

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        false
    }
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
