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
// the device, and `AudioPlayer.loadChapter` fetched the plan over the network
// anyway — so a listener who downloaded a book, boarded a plane and tapped
// Listen got "You're offline" over bytes already on their phone.
//
// The whole path is exercised end to end and with NOTHING stubbed in between:
// the real `DownloadManager` transfer writes the segments and the plan record,
// the real read-only store rebuilds the plan from what is on disk, and the real
// `AudioPlayer` plays it through a live `AVQueuePlayer` while every network call
// throws `URLError(.notConnectedToInternet)`.
//
// The book it does that over is shaped like the one the deployed backend serves:
// TWO chapters whose body segments carry the same ids — "summary", "takeaways",
// "recap" (`audio-narration-core.ts:283, :298, :305` at backend `ef6f6a7ee`) —
// over per-chapter storage keys, plus the clips a book really does share between
// chapters. A single-chapter fixture with unique ids cannot fail the way
// production fails, so a green run over one is evidence of nothing.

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
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: 1)

        // The actor announces the loaded plan through its `AsyncStream`, so the
        // model sees it a beat later. The wait is BOUNDED and its result is
        // asserted: a gate that gave up quietly would pass a player that loaded
        // nothing.
        #expect(await OfflineAudioHarness.awaitPlan(model))
        #expect(model.phase == .ready)
        #expect(model.plan?.chapterNumber == 1)
        #expect(
            model.plan?.segments.map(\.segmentId) == OfflineAudioHarness.segmentIds(chapter: 1)
        )
        // Every segment comes off this device, and the badge says so.
        #expect(model.plan?.segments.allSatisfy { $0.url.isFileURL } == true)
        #expect(model.playbackSource == .download)
        // Real audio, really playing — not merely a plan that resolved.
        #expect(await OfflineAudioHarness.awaitTrue { model.isPlaying })
        #expect(await OfflineAudioHarness.awaitRate(1, on: model.player))

        await model.stopForSessionBoundary()
    }

    @Test("each chapter plays its OWN audio, not whichever chapter was stored last")
    func eachChapterPlaysItsOwnAudio() async throws {
        // Both chapters have a segment called "summary" over two different
        // storage keys. Filed under the id alone, one file held both and the
        // last chapter downloaded won — an offline start would have narrated the
        // WRONG CHAPTER. The bytes each chapter plays are checked here, not just
        // that something played.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-own-audio")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        var urls: [Int: URL] = [:]
        for chapter in [1, 2] {
            let model = harness.makeOfflinePlayer()
            await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: chapter)
            #expect(await OfflineAudioHarness.awaitPlan(model))
            #expect(model.plan?.chapterNumber == chapter)
            #expect(model.playbackSource == .download)
            #expect(await OfflineAudioHarness.awaitTrue { model.isPlaying })

            let summary = try #require(
                model.plan?.segments.first { $0.segmentId == "summary" }
            )
            urls[chapter] = summary.url
            // The file behind THIS chapter's summary holds the object the plan
            // named for THIS chapter: each source object was stored with its own
            // distinguishable length.
            #expect(
                OfflineAudioHarness.byteCount(at: summary.url)
                    == OfflineAudioHarness.expectedBytes(
                        forPath: OfflineAudioHarness.bodyPath(chapter: chapter, segment: "summary")
                    )
            )
            await model.stopForSessionBoundary()
        }
        #expect(urls[1] != urls[2], "both chapters were played out of one file")
    }

    @Test("a chapter that was never downloaded says so instead of just 'offline'")
    func undownloadedChapterNamesTheRemedy() async throws {
        let harness = try await OfflineAudioHarness.make(namespace: "offline-none")
        defer { harness.cleanUp() }
        // Nothing downloaded at all.

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: 1)

        #expect(model.phase == .offlineNotDownloaded)
        #expect(model.phase.statusMessage?.lowercased().contains("download") == true)
        #expect(model.canRetryPlayback)

        await model.stopForSessionBoundary()
    }

    @Test("a download with no plan record is never told to download itself again")
    func downloadedBookWithNoRecordPromisesNothing() async throws {
        // Books downloaded by a build before this package have no plan record.
        // The Downloads screen still lists them — their chapters are readable
        // offline — so answering "not downloaded" here would send the listener
        // to fetch what that screen says they already have (AGENTS §15).
        let harness = try await OfflineAudioHarness.make(namespace: "offline-legacy")
        defer { harness.cleanUp() }
        try await harness.downloadBook()
        harness.removePlanRecords()

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: 1)

        #expect(model.plan == nil)
        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.lowercased().contains("download") == false)

        await model.stopForSessionBoundary()
    }

    @Test("a partly evicted chapter is never called playable offline")
    func partiallyEvictedChapterIsNotPlayable() async throws {
        let harness = try await OfflineAudioHarness.make(namespace: "offline-partial")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        // One segment file goes away — an eviction, or a purge under storage
        // pressure. The plan record still names it.
        harness.removeSegmentFile(
            path: OfflineAudioHarness.bodyPath(chapter: 1, segment: "takeaways")
        )

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: 1)

        // Not started at all: half a chapter that stops mid-sentence is a worse
        // answer than a refusal that says what happened.
        #expect(model.plan == nil)
        #expect(model.phase == .offlineIncompleteDownload)
        #expect(model.phase.statusMessage != AudioPlayerPhase.offlineNotDownloaded.statusMessage)

        await model.stopForSessionBoundary()
    }

    @Test("a segment whose record names no audio object is never played")
    func segmentWithNoSourceObjectIsNeverPlayed() async throws {
        // A segment's file is named after the OBJECT its bytes came from, so a
        // record naming no object cannot point at a file provably its own. It is
        // refused, with the absence that promises the listener nothing.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-nameless")
        defer { harness.cleanUp() }
        try await harness.downloadBook()
        harness.writeRecordWithoutSourceObjects(chapter: 1)

        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: 1)

        #expect(model.plan == nil)
        #expect(model.isPlaying == false)
        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.lowercased().contains("download") == false)

        await model.stopForSessionBoundary()
    }

    @Test("with no download owner to ask, nothing is claimed about downloads")
    func undeterminedAvailabilityPromisesNothing() async throws {
        let harness = try await OfflineAudioHarness.make(namespace: "offline-unknown")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        // The book IS downloaded; this player has no owner to ask. Reporting
        // "not downloaded" would send the listener to fetch what they already
        // have (unknown != empty).
        let model = harness.makeOfflinePlayer(withDownloads: false)
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: 1)

        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.lowercased().contains("download") == false)

        await model.stopForSessionBoundary()
    }
}

// MARK: - Harness

/// One account's real download stack plus a player whose network is refused,
/// over a book shaped like the one the deployed route serves.
@MainActor
struct OfflineAudioHarness {
    static let bookId = "offline-audio-book"
    static let accountA = "account-a"
    static let greetingId = "greeting-warm"

    let manager: DownloadManager
    let resources: AccountPersistenceResources
    let preferences: AppPreferences
    let root: URL

    // MARK: - The shape the backend actually serves

    /// One chapter's plan, id for id and key for key as the deployed route
    /// builds it: shared clips over shared objects, bodies over per-chapter
    /// objects under ids that repeat in every chapter.
    ///
    /// The paths end in `.wav` because the stand-in transfer writes real WAV
    /// bytes, and the media-type hint a downloaded file is opened with comes
    /// from the recorded path — a hint that misnames the bytes cannot open them.
    /// One line of a chapter's plan, as the route emits it.
    struct PlanSegment {
        let id: String
        let path: String
        let kind: AudioSegmentKind
    }

    static func segments(chapter: Int) -> [PlanSegment] {
        [
            PlanSegment(id: greetingId, path: "/narration/greetings/warm.wav", kind: .greeting),
            PlanSegment(
                id: "book-intro",
                path: "/narration/books/\(bookId)/intro.wav",
                kind: .bookIntro
            ),
            PlanSegment(
                id: "chapter-number-\(chapter)",
                path: "/narration/chapter-numbers/\(chapter).wav",
                kind: .chapterNumber
            ),
            PlanSegment(
                id: "summary", path: bodyPath(chapter: chapter, segment: "summary"), kind: .summary
            ),
            PlanSegment(
                id: "takeaways",
                path: bodyPath(chapter: chapter, segment: "takeaways"),
                kind: .takeaways
            ),
            PlanSegment(
                id: "recap", path: bodyPath(chapter: chapter, segment: "recap"), kind: .recap
            ),
            PlanSegment(
                id: "closing-standard",
                path: "/narration/closings/standard.wav",
                kind: .closing
            )
        ]
    }

    /// `chapterBodySegmentS3Key(bookId, chapterNumber, tone, variant, seg)`.
    static func bodyPath(chapter: Int, segment: String) -> String {
        "/narration/books/\(bookId)/chapters/\(chapter)/neutral/v1/\(segment).wav"
    }

    static func segmentIds(chapter: Int) -> [String] { segments(chapter: chapter).map(\.id) }
    /// Every DISTINCT audio object the two chapters name, in a stable order.
    static let objectPaths: [String] = [1, 2]
        .flatMap { segments(chapter: $0).map(\.path) }
        .reduce(into: [String]()) { unique, path in
            if !unique.contains(path) { unique.append(path) }
        }

    /// A distinguishable length per object, so "this chapter played its own
    /// audio" is checked from the bytes, not from the file name.
    static func seconds(forPath path: String) -> Double {
        guard let index = objectPaths.firstIndex(of: path) else { return 1 }
        return 1 + Double(index) * 0.25
    }

    /// The size of the silent WAV written for an object (44-byte header).
    static func expectedBytes(forPath path: String) -> Int {
        44 + Int(Double(8_000) * seconds(forPath: path)) * 2
    }

    static func byteCount(at url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int) ?? -1
    }

    static func plan(chapter: Int) -> AudioNarrationPlan {
        AudioNarrationPlan(
            bookId: bookId,
            chapterNumber: chapter,
            chapterTitle: "Chapter \(chapter)",
            bookTitle: "Offline Audio Book",
            coverEmoji: "🎧",
            coverColor: "#3B82F6",
            segments: segments(chapter: chapter).map { segment in
                AudioSegment(
                    segmentId: segment.id,
                    kind: segment.kind,
                    // Presigned exactly as the route answers: the signature is
                    // part of the URL and not part of the object's identity.
                    url: URL(
                        string: "https://example.invalid\(segment.path)?X-Amz-Signature=deadbeef"
                    )!,
                    durationSeconds: seconds(forPath: segment.path)
                )
            }
        )
    }

    // MARK: - Wiring

    static func make(namespace: String) async throws -> OfflineAudioHarness {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "OfflineAudioPlaybackTests-\(UUID().uuidString)")
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: namespace)
        let defaults = UserDefaults(suiteName: UUID().uuidString) ?? .standard
        let preferences = AppPreferences(defaults: defaults, keyPrefix: "\(namespace).")
        preferences.downloadOverWifiOnly = false
        preferences.downloadStorageLimitGB = 0

        let api = MockAPIClient()
        let manifest = BookManifest(
            bookId: bookId,
            title: "Offline Audio Book",
            author: "Tester",
            categories: [],
            tags: [],
            cover: nil,
            variantFamily: .unknown(""),
            chapters: [1, 2].map { number in
                BookManifestChapter(
                    chapterId: "ch-\(number)",
                    number: number,
                    title: "Chapter \(number)",
                    readingTimeMinutes: 5,
                    chapterKey: nil,
                    quizKey: nil
                )
            }
        )
        try await api.setStub(manifest, for: "/book/books/\(bookId)")
        for number in [1, 2] {
            try await api.setStub(
                chapterResponse(number: number),
                for: "/book/books/\(bookId)/chapters/\(number)"
            )
            try await api.setStub(
                Fixtures.quizSession, for: "/book/books/\(bookId)/chapters/\(number)/quiz"
            )
            try await api.setStub(
                plan(chapter: number),
                for: "/book/books/\(bookId)/chapters/\(number)/audio"
            )
        }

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
            root: root
        )
    }

    /// The EMH fixture re-numbered (one durable row each), both chapters reported unlocked.
    static func chapterResponse(number: Int) throws -> ChapterResponse {
        let data = try JSONCoding.encoder.encode(Fixtures.chapterEMH)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var chapter = try #require(json["chapter"] as? [String: Any])
        chapter["number"] = number
        chapter["chapterId"] = "ch-\(number)"
        json["chapter"] = chapter
        json["progress"] = (json["progress"] as? [String: Any] ?? [:]).merging(["unlockedThroughChapterNumber": 2]) { $1 }
        return try JSONCoding.decoder.decode(
            ChapterResponse.self,
            from: JSONSerialization.data(withJSONObject: json)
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
    /// device out of range produces. Wired exactly as `SessionScope` wires
    /// production — the real store over this account's real download file
    /// store, with the real owner answering what the files cannot.
    func makeOfflinePlayer(withDownloads: Bool = true) -> AudioPlayerModel {
        let manager = manager
        return AudioPlayerModel(
            player: AudioPlayer(
                repository: NetworkRefusedAudioRepository(),
                downloadedPlans: withDownloads
                    ? DownloadedAudioPlanStore(
                        fileStore: resources.downloadFileStore,
                        holdsDownload: { bookId in
                            await manager.downloadAvailability(
                                bookId: bookId, userId: Self.accountA
                            ) != .notDownloaded
                        }
                    )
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
        DownloadedAudioPlanFile.keys(bookId: Self.bookId, in: resources.downloadFileStore)
    }

    func removePlanRecords() {
        DownloadedAudioPlanFile.removeAll(bookId: Self.bookId, in: resources.downloadFileStore)
    }

    func fileKey(forPath path: String) -> String {
        CachedDownloadedSegment.fileStoreKey(
            segmentId: DownloadedSegmentIdentity.storageId(forSourcePath: path) ?? path
        )
    }

    func removeSegmentFile(path: String) {
        try? resources.downloadFileStore.remove(named: fileKey(forPath: path))
    }

    func segmentFileBytes() -> Int64 {
        Self.objectPaths.reduce(Int64(0)) { total, path in
            let url = resources.downloadFileStore.url(for: fileKey(forPath: path))
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64
            return total + (size ?? 0)
        }
    }

    /// How many distinct audio objects this account has stored rows for.
    func transferredObjectCount() async -> Int {
        let bg = BackgroundStore(modelContainer: resources.controller.container)
        return ((try? await bg.segmentIds(bookId: Self.bookId, userId: Self.accountA)) ?? []).count
    }

    /// Rewrites a chapter's record with segments that name NO source object:
    /// the one shape left that no file on this device can be attributed to.
    func writeRecordWithoutSourceObjects(chapter: Int) {
        try? DownloadedAudioPlanFile.write(
            AudioNarrationPlan(
                bookId: Self.bookId,
                chapterNumber: chapter,
                chapterTitle: "Chapter \(chapter)",
                bookTitle: "Offline Audio Book",
                coverEmoji: nil,
                coverColor: nil,
                segments: Self.segments(chapter: chapter).map { segment in
                    AudioSegment(
                        segmentId: segment.id,
                        kind: segment.kind,
                        url: URL(string: "https://example.invalid")!,
                        durationSeconds: 2
                    )
                }
            ),
            in: resources.downloadFileStore
        )
    }

    /// A record for a chapter whose transfer never finished: no durable row
    /// anywhere, just bytes an earlier run left behind.
    func writeOrphanPlanRecord(chapterNumber: Int) {
        try? DownloadedAudioPlanFile.write(
            AudioNarrationPlan(
                bookId: Self.bookId,
                chapterNumber: chapterNumber,
                chapterTitle: "Chapter \(chapterNumber)",
                bookTitle: "Offline Audio Book",
                coverEmoji: nil,
                coverColor: nil,
                segments: [
                    AudioSegment(
                        segmentId: "leftover-seg",
                        kind: .summary,
                        url: URL(string: "https://example.invalid/leftover.wav")!,
                        durationSeconds: 2
                    )
                ]
            ),
            in: resources.downloadFileStore
        )
    }

    // MARK: - Bounded waits

    /// Waits, bounded, for the plan the actor announced to reach the model.
    ///
    /// ~2 s of wall clock, and the CALLER asserts the result: a gate that gave
    /// up quietly would let the suite proceed on a false premise, and one that
    /// waited forever would hang a parallel run instead of failing it.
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
    static func awaitRate(
        _ expected: Float,
        on player: AudioPlayer,
        attempts: Int = 2_000
    ) async -> Bool {
        for _ in 0..<attempts {
            if await player.currentState.rate == expected { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await player.currentState.rate == expected
    }
}

// MARK: - Doubles

/// A transfer that writes REAL playable audio, so "it plays offline" is a claim
/// about a live `AVQueuePlayer` rather than about a file's existence. Each
/// object gets its own length, so the bytes a chapter plays identify it.
actor SilentAudioSegmentDownloader: SegmentDownloading {
    nonisolated let sessionIdentifier = "test.offline.audio.segment.session"

    func download(from url: URL, to destination: URL) async throws {
        try SilentAudio.write(
            to: destination,
            seconds: await OfflineAudioHarness.seconds(forPath: url.path)
        )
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
        increment: KeyedListeningIncrement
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
