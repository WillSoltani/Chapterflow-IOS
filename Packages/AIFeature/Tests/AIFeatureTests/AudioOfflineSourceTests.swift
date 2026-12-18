import CoreKit
import Foundation
import Testing
@testable import AIFeature
import Models
import Networking
import Persistence

// MARK: - WP-AUDIO-OFFLINE-01, from AIFeature's side
//
// The cross-package proof — a real `DownloadManager` transfer played by a real
// `AudioPlayer` with the network refused — lives in `LibraryFeatureTests`
// (`OfflineAudioPlaybackTests`), because only that package owns both halves.
// This suite pins what THIS package promises: the download owner is asked before
// the network and its answer is preferred; a failure says which of the three
// things happened; and a chapter playing off the device is never answered with a
// network refetch it cannot make.

@Suite("Audio offline source")
struct AudioOfflineSourceTests {

    private static let bookId = "b-atomic-habits"

    @Test("a downloaded chapter is played without the network being asked at all")
    func downloadedChapterNeverFetches() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId, chapterNumber: 3)
        defer { fixture.cleanUp() }
        let repository = CountingPlanRepository()
        let downloads = StubDownloadedPlans(
            chapter: DownloadedAudioChapter(plan: fixture.plan, mediaTypes: [:])
        )
        let player = AudioPlayer(repository: repository, downloadedPlans: downloads)

        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 3)

        // Not one request. The route is per-user, personalises its greeting by
        // time of day and mints presigned URLs — and on a metered or dead link
        // it is exactly what the download was made to avoid.
        #expect(await repository.requestedChapters.isEmpty)
        let state = await player.currentState
        #expect(state.plan?.segments.map(\.segmentId) == fixture.plan.segments.map(\.segmentId))

        await player.stopForSessionBoundary()
    }

    @Test("the next chapter is prefetched from downloads, so listening survives the boundary")
    func prefetchPrefersDownloads() async throws {
        // Without this a downloaded book played exactly ONE chapter out of range
        // and then stopped at the boundary: the prefetch is a network fetch and
        // there is no network.
        let current = try AudioTransportFixtures.silentPlan(bookId: Self.bookId, chapterNumber: 1)
        defer { current.cleanUp() }
        let next = try AudioTransportFixtures.silentPlan(bookId: Self.bookId, chapterNumber: 2)
        defer { next.cleanUp() }
        let repository = CountingPlanRepository(error: URLError(.notConnectedToInternet))
        let downloads = StubDownloadedPlans(chapters: [
            1: DownloadedAudioChapter(plan: current.plan, mediaTypes: [:]),
            2: DownloadedAudioChapter(plan: next.plan, mediaTypes: [:])
        ])
        let player = AudioPlayer(repository: repository, downloadedPlans: downloads)
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)

        await player.prefetchNextChapter()

        #expect(await repository.requestedChapters.isEmpty)
        await player.handleChapterEndForTest()
        let state = await player.currentState
        #expect(state.plan?.chapterNumber == 2)

        await player.stopForSessionBoundary()
    }

    @Test("a failed segment on a downloaded chapter is terminal and names the missing download")
    func downloadedChapterFailureIsTerminalAndNamed() async throws {
        // A local file has no presigned URL to expire, so there is nothing a
        // refetch could refresh — and re-deriving the same files would answer a
        // failed item with the identical item, forever.
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId, chapterNumber: 1)
        defer { fixture.cleanUp() }
        let repository = CountingPlanRepository()
        let downloads = StubDownloadedPlans(
            chapter: DownloadedAudioChapter(
                plan: fixture.plan,
                mediaTypes: [fixture.plan.segments[0].segmentId: "audio/wav"]
            )
        )
        let player = AudioPlayer(repository: repository, downloadedPlans: downloads)
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { () -> [String] in
            var seen: [String] = []
            for await update in updates {
                switch update {
                case .error(let message): seen.append("error:\(message)")
                case .failed(let phase): seen.append("error:\(phase.statusMessage ?? "")")
                case .recovering: seen.append("recovering")
                default: break
                }
            }
            return seen
        }
        #expect(await player.awaitSubscriberForTest())

        // The bytes went away between starting and the failure.
        await downloads.setAvailability(.absent(.incomplete))
        await player.handleItemFailure(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist)
        )

        await player.stopForSessionBoundary()
        let seen = await collected.value
        #expect(seen.contains { $0.hasPrefix("error:") })
        #expect(seen.contains("recovering") == false)
        #expect(seen.contains { $0.lowercased().contains("download") })
        // Nothing was asked of a network that is not there.
        #expect(await repository.requestedChapters.isEmpty)
    }

    @Test("what the listener is told separates the three offline cases")
    func offlinePhasesAreDistinctAndActionable() {
        let notDownloaded = AudioPlayerPhase.forFailure(AudioChapterLoadFailure(
            underlying: URLError(.notConnectedToInternet), absence: .notDownloaded
        ))
        let incomplete = AudioPlayerPhase.forFailure(AudioChapterLoadFailure(
            underlying: AppError.offline, absence: .incomplete
        ))
        // What a load with nothing established about downloads really throws: the
        // bare error (`AudioPlayer.loadChapter` does not wrap an undetermined
        // absence, because the wrapper would carry no information).
        let undetermined = AudioPlayerPhase.forFailure(URLError(.notConnectedToInternet))
        #expect(notDownloaded == .offlineNotDownloaded)
        #expect(incomplete == .offlineIncompleteDownload)
        // Nothing was established about downloads, so nothing is claimed —
        // the unchanged message (unknown != empty).
        #expect(undetermined == .offline)
        #expect(undetermined.statusMessage == AudioPlayerPhase.offline.statusMessage)

        #expect(notDownloaded.statusMessage != incomplete.statusMessage)
        #expect(notDownloaded.statusMessage?.lowercased().contains("download") == true)
        #expect(incomplete.statusMessage?.lowercased().contains("download") == true)
        for phase in [notDownloaded, incomplete] {
            #expect(phase.isFailure)
            #expect(phase.statusSymbolName != nil)
        }
    }

    @Test("a server refusal keeps its own description even when nothing is downloaded")
    func serverRefusalIsNotRenamedByTheDownloadState() {
        // The absence only ever refines a CONNECTIVITY failure. A 404 answered
        // by the server is not "you're offline", whatever the downloads say.
        let phase = AudioPlayerPhase.forFailure(AudioChapterLoadFailure(
            underlying: AppError.notFound, absence: .notDownloaded
        ))
        if case .error = phase {} else {
            Issue.record("a server refusal must keep its own description")
        }
    }

    @MainActor
    @Test("the badge claims a download only when every segment is on the device")
    func playbackSourceIsMeasuredFromThePlan() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId, chapterNumber: 1)
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let model = AudioListeningHarness.makeModel(clock: clock)

        // Nothing loaded: no claim.
        #expect(model.playbackSource == .streaming)
        #expect(model.playbackSource.badgeText == nil)

        model.handle(.planLoaded(fixture.plan, AudioTimeline(durations: [60, 60])))
        #expect(model.playbackSource == .download)
        #expect(model.playbackSource.badgeText != nil)

        // One remote segment is enough to make "Downloaded" a lie.
        let mixed = AudioNarrationPlan(
            bookId: Self.bookId,
            chapterNumber: 1,
            chapterTitle: "Mixed",
            bookTitle: "Atomic Habits",
            coverEmoji: nil,
            coverColor: nil,
            segments: fixture.plan.segments + [
                AudioSegment(
                    segmentId: "remote-1",
                    kind: .summary,
                    url: URL(string: "https://example.invalid/remote-1.mp3")!,
                    durationSeconds: 30
                )
            ]
        )
        model.handle(.planLoaded(mixed, AudioTimeline(durations: [60, 60, 30])))
        #expect(model.playbackSource == .streaming)

        await model.stopForSessionBoundary()
    }
}

// MARK: - Doubles

/// The download owner's answer, controllable, recording nothing it was not asked.
private actor StubDownloadedPlans: DownloadedAudioPlanProviding {
    private var chapters: [Int: DownloadedAudioChapter]
    private var override: DownloadedAudioAvailability?

    init(chapter: DownloadedAudioChapter) {
        chapters = [chapter.plan.chapterNumber: chapter]
    }

    init(chapters: [Int: DownloadedAudioChapter]) {
        self.chapters = chapters
    }

    func setAvailability(_ availability: DownloadedAudioAvailability) {
        override = availability
    }

    func downloadedAudio(
        bookId: String,
        chapterNumber: Int
    ) async -> DownloadedAudioAvailability {
        if let override { return override }
        guard let chapter = chapters[chapterNumber] else { return .absent(.notDownloaded) }
        return .playable(chapter)
    }
}

/// A repository that records every plan request — so "the network was never
/// asked" is an assertion about calls, not about an outcome.
private actor CountingPlanRepository: AudioRepository {
    private(set) var requestedChapters: [Int] = []
    private let error: (any Error)?

    init(error: (any Error)? = nil) {
        self.error = error
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        requestedChapters.append(chapterNumber)
        if let error { throw error }
        return .makeFake(bookId: bookId, chapterNumber: chapterNumber)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: KeyedListeningIncrement
    ) async throws {}

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        false
    }
}
