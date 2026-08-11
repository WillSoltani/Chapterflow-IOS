import CoreKit
import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import AIFeature

// WP-AUDIO-02 — offline listening, and the failure that used to be silent.
//
// Two defects, one story. `AudioPlayer.loadChapter` always went to the network,
// so a chapter whose audio was already on the device could not start with the
// radio off; and when that fetch failed, `plan` stayed nil, the mini-player
// gated itself off, and a tapped Listen produced NOTHING — no message, no
// retry. The documentation meanwhile justified the durable outbox row with "a
// commute listened to in airplane mode", which could not happen.
//
// These tests hold both halves: a complete download starts with zero fetches,
// the listening it produces is measured and made durable when nothing can
// transmit it, and every failure is nameable, visible and retryable.

@MainActor
@Suite("Audio offline and failure visibility")
struct AudioOfflineTests {

    private static let bookId = "b-atomic-habits"

    private static func downloadedChapters() -> [AudioNarrationPlan] {
        [
            .makeFake(bookId: bookId, chapterNumber: 1),
            .makeFake(bookId: bookId, chapterNumber: 2)
        ]
    }

    // MARK: - Visibility

    @Test("a load that fails offline is visible, named and retryable")
    func failedLoadIsVisible() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        // The bar appears at all — its old gate required a loaded plan, which a
        // failed load never produces.
        #expect(model.showMiniPlayer)
        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.isEmpty == false)
        #expect(model.phase.statusSymbolName != nil)
        #expect(model.canRetryPlayback)

        await model.stopForSessionBoundary()
    }

    @Test("a server refusal is reported as itself, not as being offline")
    func serverRefusalIsNotCalledOffline() {
        // Telling a listener to check their connection when the server answered
        // and said no sends them to fix something that is not broken.
        #expect(AudioPlayerModel.failurePhase(for: AppError.offline) == .offline)
        #expect(
            AudioPlayerModel.failurePhase(for: URLError(.notConnectedToInternet)) == .offline
        )
        #expect(AudioPlayerModel.isConnectivityFailure(AppError.notFound) == false)
        #expect(
            AudioPlayerModel.isConnectivityFailure(
                AppError.server(code: "x", message: "y", requestId: nil)
            ) == false
        )
        if case .error = AudioPlayerModel.failurePhase(for: AppError.notFound) {} else {
            Issue.record("a server refusal must keep its own description")
        }
    }

    @Test("a stopped player shows nothing")
    func stoppedPlayerIsIdle() async throws {
        // The looser mini-player gate must not resurrect a bar for an account
        // that has gone away.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 1)
        #expect(model.showMiniPlayer)

        await model.stopForSessionBoundary()

        #expect(model.phase == .idle)
        #expect(model.showMiniPlayer == false)
        #expect(model.canRetryPlayback == false)
    }

    // MARK: - Playing a download

    @Test("a downloaded chapter starts with no network at all")
    func downloadedChapterStartsWithNoNetwork() async throws {
        let clock = AudioListeningClock()
        // Every fetch fails, exactly as it does in airplane mode.
        let repository = FakeAudioRepository(
            errorToThrow: URLError(.notConnectedToInternet),
            downloadedPlans: Self.downloadedChapters()
        )
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        #expect(model.phase.isFailure == false)
        #expect(model.isDownloaded)
        // Not "the fetch failed and we recovered": no fetch was attempted. A
        // plan request for bytes the device already holds is a billable round
        // trip and one more way to fail on a bad link.
        #expect(await repository.fetchCallCount == 0)

        await model.stopForSessionBoundary()
    }

    @Test("a chapter that is not downloaded never claims to be")
    func undownloadedChapterDoesNotClaimOffline() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        #expect(model.isDownloaded == false)
        #expect(await repository.fetchCallCount >= 1)

        await model.stopForSessionBoundary()
    }

    @Test("the offline badge follows the chapter that is actually playing")
    func downloadBadgeFollowsTheCurrentChapter() async throws {
        // Chapter 1 downloaded, chapter 2 streaming, is the ordinary case. The
        // model never calls `play()` for chapter 2 — the actor auto-advances on
        // its own — so the announcement is the only chance to stop claiming
        // "plays without a connection" over a chapter that is streaming.
        let clock = AudioListeningClock()
        let model = AudioListeningHarness.makeModel(clock: clock)

        model.handle(.planLoaded(
            .makeFake(bookId: Self.bookId, chapterNumber: 1),
            AudioTimeline(durations: [10, 120]),
            downloaded: true
        ))
        #expect(model.isDownloaded)

        model.handle(.planLoaded(
            .makeFake(bookId: Self.bookId, chapterNumber: 2),
            AudioTimeline(durations: [10, 120]),
            downloaded: false
        ))
        #expect(model.isDownloaded == false)

        // An expiry recovery refetches from the network and announces the fresh
        // plan the same way; a badge left over from the download would survive
        // the very fetch that disproved it.
        model.handle(.planLoaded(
            .makeFake(bookId: Self.bookId, chapterNumber: 2),
            AudioTimeline(durations: [10, 120])
        ))
        #expect(model.isDownloaded == false)

        await model.stopForSessionBoundary()
    }

    @Test("auto-advance announces the next chapter's real download state")
    func autoAdvanceAnnouncesTheResolvedDownloadState() async throws {
        // The actor already tracked this correctly; nothing carried it out, so
        // the badge went stale at the chapter boundary.
        let repository = FakeAudioRepository(
            plan: .makeFake(bookId: Self.bookId, chapterNumber: 2),
            downloadedPlans: [.makeFake(bookId: Self.bookId, chapterNumber: 1)]
        )
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        #expect(await player.isCurrentChapterDownloaded)
        await player.prefetchNextChapter()
        #expect(await player.isNextChapterDownloaded == false)

        let updates = await player.updates()
        let collected = Task { () -> [Bool] in
            var seen: [Bool] = []
            for await update in updates {
                if case .planLoaded(_, _, let downloaded) = update { seen.append(downloaded) }
            }
            return seen
        }
        // `updates()` subscribes asynchronously; emitting before it lands would
        // observe nothing and pass on an emission that never happened.
        await player.awaitSubscriberForTest()

        await player.handleChapterEndForTest()
        // Finishes every continuation, so the collector terminates instead of
        // hanging when the emission under test is the one that never arrives.
        await player.stopForSessionBoundary()

        #expect(await collected.value == [false])
    }

    @Test("listening from a downloaded chapter is measured and made durable")
    func offlineListeningIsBankedDurably() async throws {
        // The claim the outbox row is documented with, end to end: a commute
        // listened to from a download with the radio off records the minutes it
        // was really given, even though nothing can transmit them.
        let clock = AudioListeningClock()
        let repository = OfflineAudioRepository(downloaded: Self.downloadedChapters())
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 1)
        model.handle(.planLoaded(
            .makeFake(bookId: Self.bookId, chapterNumber: 1),
            AudioTimeline(durations: [10, 120])
        ))
        model.handle(.playingChanged(true))

        // Two minutes of a commute, observed at the cadence the heartbeat runs
        // at: a gap longer than `maxCountedGapSeconds` is a suspended app and
        // counts nothing, so real listening is always measured in shorter steps.
        clock.advance(60)
        model.observeListening()
        clock.advance(60)
        let ended = clock.now
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        // Nothing reached the server, so the time is still owed, not lost and
        // not reported as recorded.
        #expect(await repository.postAttempts == 1)
        #expect(model.listeningAccrual.unconfirmedMs == 120_000)

        // Backgrounding, or anything else that may be the last chance to run,
        // hands it to the account's own outbox.
        await model.persistUnpostedListening()

        let rows = await repository.durableRows
        #expect(rows.map(\.deltaMs) == [120_000])
        #expect(rows.map(\.occurredAt) == [ended])
        #expect(rows.first?.chapterNumber == 1)
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    // MARK: - Retry

    @Test("retry replays the same chapter, and succeeds when the link returns")
    func retryReplaysTheSameChapter() async throws {
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository()
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 4, startAt: 90)
        #expect(model.phase == .offline)

        await repository.setFailing(false)
        await model.retryLastPlay()

        #expect(model.phase.isFailure == false)
        // The SAME chapter, not chapter 1 and not the last one that worked.
        #expect(await repository.requestedChapters.filter { $0 == 4 }.count == 2)

        await model.stopForSessionBoundary()
    }

    @Test("a retry after a finalized boundary does nothing")
    func retryIsRefusedAfterTeardown() async throws {
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository()
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 4)
        let attempts = await repository.requestedChapters.count

        await model.stopForSessionBoundary()
        await model.retryLastPlay()

        #expect(await repository.requestedChapters.count == attempts)
        #expect(model.phase == .idle)
    }

    // MARK: - The live offline store

    @Test("the live repository only calls a chapter playable offline when it is")
    func liveRepositoryValidatesTheDownloadBeforeClaimingIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "audio-offline-\(UUID().uuidString)")
        let store = try FileStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let plan = AudioNarrationPlan.makeFake(bookId: Self.bookId, chapterNumber: 3)
        let repository = LiveAudioRepository(
            client: PlanServingAPIClient(plan: plan),
            downloadStore: store
        )

        // Nothing downloaded yet.
        #expect(repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 3) == nil)

        // A STREAM is not a download, and it leaves nothing behind in the
        // download owner's store. Writing a plan record here would be a file
        // that owner's inventory could not count and whose "delete downloads"
        // could not reclaim — and it could never make the chapter playable
        // anyway, because streaming stores no segment bytes.
        _ = try await repository.fetchPlan(bookId: Self.bookId, chapterNumber: 3)
        #expect(DownloadedAudioPlanStore.fileNames(bookId: Self.bookId, in: store).isEmpty)
        #expect(repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 3) == nil)

        // The download producer records the plan it fetched. Still not playable:
        // the segments themselves are not on disk yet.
        DownloadedAudioPlanStore.save(plan, in: store)
        #expect(repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 3) == nil)

        // `DownloadManager` writes each segment under `audio_<segmentId>`; that
        // shared key is what lets the player use downloads it did not make.
        for segment in plan.segments {
            try store.write(
                Data("mp3".utf8),
                named: CachedDownloadedSegment.fileStoreKey(segmentId: segment.segmentId)
            )
        }
        let resolved = try #require(
            repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 3)
        )
        // Same chapter, in the same order, with the same roles and durations —
        // none of which the app may invent.
        #expect(resolved.bookId == plan.bookId)
        #expect(resolved.chapterNumber == plan.chapterNumber)
        #expect(resolved.chapterTitle == plan.chapterTitle)
        #expect(resolved.segments.map(\.segmentId) == plan.segments.map(\.segmentId))
        #expect(resolved.segments.map(\.kind) == plan.segments.map(\.kind))
        #expect(resolved.segments.map(\.durationSeconds) == plan.segments.map(\.durationSeconds))
        // Every URL points at a file on THIS device. No presigned URL is ever
        // written to disk, so an offline start cannot reach for an expired one.
        #expect(resolved.segments.allSatisfy { $0.url.isFileURL })
        #expect(resolved.segments.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
        #expect(
            repository.localURL(for: plan.segments[0].segmentId, in: store.root) != nil
        )

        // One evicted segment makes the chapter un-playable again — a partial
        // download is not a download (AGENTS §15).
        try store.remove(
            named: CachedDownloadedSegment.fileStoreKey(segmentId: plan.segments[1].segmentId)
        )
        #expect(repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 3) == nil)

        // A different chapter of the same book is not served by this record.
        #expect(repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 4) == nil)
    }

    @Test("a plan record is reclaimable and never serves another book")
    func planRecordsAreOwnedByTheDownloadStore() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "audio-plan-record-\(UUID().uuidString)")
        let store = try FileStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let mine = AudioNarrationPlan.makeFake(bookId: "b-one", chapterNumber: 1)
        let other = AudioNarrationPlan.makeFake(bookId: "b/../two", chapterNumber: 1)
        DownloadedAudioPlanStore.save(mine, in: store)
        DownloadedAudioPlanStore.save(other, in: store)

        // An id carrying path separators cannot escape the store, and cannot
        // collide with another book's record.
        #expect(DownloadedAudioPlanStore.fileNames(bookId: "b-one", in: store).count == 1)
        #expect(DownloadedAudioPlanStore.fileNames(bookId: "b/../two", in: store).count == 1)
        #expect(DownloadedAudioPlanStore.storedBytes(bookId: "b-one", in: store) > 0)

        // Deleting one book's download reclaims exactly its own records. These
        // bytes have no row behind them, so nothing else could ever free them.
        #expect(DownloadedAudioPlanStore.removeAll(bookId: "b-one", in: store).count == 1)
        #expect(DownloadedAudioPlanStore.fileNames(bookId: "b-one", in: store).isEmpty)
        #expect(DownloadedAudioPlanStore.storedBytes(bookId: "b-one", in: store) == 0)
        #expect(DownloadedAudioPlanStore.fileNames(bookId: "b/../two", in: store).count == 1)
    }

    @Test("a repository with no download store reports no offline storage")
    func liveRepositoryWithoutAStoreClaimsNothing() {
        let repository = LiveAudioRepository(client: PlanServingAPIClient(plan: .makeFake()))
        #expect(repository.offlineDirectory == nil)
        #expect(repository.downloadedPlan(bookId: Self.bookId, chapterNumber: 1) == nil)
    }
}

// MARK: - Doubles

/// Serves one plan and never touches the network.
private struct PlanServingAPIClient: APIClientProtocol {
    let plan: AudioNarrationPlan

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let data = try JSONEncoder().encode(AudioNarrationResponse(plan: plan))
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// Airplane mode: every request fails, some chapters are downloaded, and the
/// durable outbox works — which is exactly the state the offline story claims.
private actor OfflineAudioRepository: AudioRepository {
    private let base = FakeAudioRepository()
    private nonisolated let downloaded: [String: AudioNarrationPlan]
    private(set) var postAttempts = 0

    init(downloaded: [AudioNarrationPlan]) {
        self.downloaded = Dictionary(
            downloaded.map { ("\($0.bookId)#\($0.chapterNumber)", $0) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    var durableRows: [FakeAudioRepository.DurableListeningRow] {
        get async { await base.durableListeningRows }
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        throw URLError(.notConnectedToInternet)
    }

    func downloadSegment(
        remoteURL: URL, segmentId: String, to directory: URL
    ) async throws -> URL {
        throw URLError(.notConnectedToInternet)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? {
        directory.appending(path: segmentId)
    }

    nonisolated var offlineDirectory: URL? { URL(fileURLWithPath: "/offline-audio") }

    nonisolated func downloadedPlan(
        bookId: String, chapterNumber: Int
    ) -> AudioNarrationPlan? {
        downloaded["\(bookId)#\(chapterNumber)"]
    }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        postAttempts += 1
        throw URLError(.notConnectedToInternet)
    }

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await base.enqueueUnpostedListeningSession(
            bookId: bookId, chapterNumber: chapterNumber,
            sessionId: sessionId, post: post
        )
    }
}

/// A link that is down and then comes back, recording exactly what was asked for.
private actor FlakyPlanRepository: AudioRepository {
    private let base = FakeAudioRepository()
    private var isFailing = true
    private(set) var requestedChapters: [Int] = []

    func setFailing(_ failing: Bool) { isFailing = failing }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        requestedChapters.append(chapterNumber)
        if isFailing { throw URLError(.notConnectedToInternet) }
        return .makeFake(bookId: bookId, chapterNumber: chapterNumber)
    }

    func downloadSegment(
        remoteURL: URL, segmentId: String, to directory: URL
    ) async throws -> URL {
        try await base.downloadSegment(
            remoteURL: remoteURL, segmentId: segmentId, to: directory
        )
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        try await base.postAudioSessionEvent(
            event: event,
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: sessionId,
            increment: increment
        )
    }

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await base.enqueueUnpostedListeningSession(
            bookId: bookId, chapterNumber: chapterNumber,
            sessionId: sessionId, post: post
        )
    }
}
