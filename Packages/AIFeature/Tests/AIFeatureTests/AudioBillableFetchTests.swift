import CoreKit
import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import AIFeature

// W1-AUDIO-DOWNLOADS targets I and J (CL-083).
//
// `GET …/audio?mode=plan` is BILLABLE: the deployed route generates and caches
// ElevenLabs narration on demand. Every plan GET this app makes on its own —
// next-chapter prefetch, expiry recovery, the prefetch chained after an
// auto-advance — is money spent on the listener's behalf, so each one has to be
// earned by real listening and none may repeat for the same chapter inside the
// automatic window. A counting repository pins the numbers: a counter is the
// only thing that can see a GET that should not have been sent.

/// An ``AudioRepository`` that counts every plan GET per chapter and can be
/// made to fail after the fact.
///
/// It serves `plan` for every chapter it is asked for (re-labelled with the
/// requested chapter number), so a queue built from it plays the local silent
/// assets the plan names rather than going to the network.
actor CountingAudioPlanRepository: AudioRepository {
    private let plan: AudioNarrationPlan
    private let expiresAt: Date?
    private var failure: (any Error)?
    private(set) var requestedChapters: [Int] = []

    init(plan: AudioNarrationPlan, expiresAt: Date? = nil) {
        self.plan = plan
        self.expiresAt = expiresAt
    }

    func setFailure(_ error: (any Error)?) {
        failure = error
    }

    func fetches(chapter: Int) -> Int {
        requestedChapters.filter { $0 == chapter }.count
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        requestedChapters.append(chapterNumber)
        if let failure { throw failure }
        return AudioNarrationPlan(
            bookId: bookId,
            chapterNumber: chapterNumber,
            chapterTitle: plan.chapterTitle,
            bookTitle: plan.bookTitle,
            coverEmoji: plan.coverEmoji,
            coverColor: plan.coverColor,
            segments: plan.segments,
            expiresAt: expiresAt
        )
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {}

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool { false }
}

@Suite("Audio billable plan fetches")
struct AudioBillableFetchTests {

    static let bookId = "b-atomic-habits"

    // MARK: - I: no prefetch before the listener has listened

    @Test("loading a chapter does not prefetch the next plan before the listening threshold")
    func loadDoesNotPrefetchNextPlanBeforeListeningThreshold() async throws {
        // 180 s of chapter: the threshold is 90 s (half), well before the last minute.
        let fixture = try AudioTransportFixtures.silentPlan(segmentDurations: [90, 90])
        defer { fixture.cleanUp() }
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)

        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        // Exactly what `AudioPlayerModel.play` runs the moment a load succeeds.
        await player.prefetchNextChapter()

        #expect(await repository.fetches(chapter: 2) == 0, "the next chapter was bought on load")
        #expect(await repository.fetches(chapter: 1) == 1)

        // A listener who skims the opening has still not earned the next chapter.
        await player.seek(to: 60)
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 2) == 0, "one third of a chapter is not intent")

        await player.stopForSessionBoundary()
    }

    // MARK: - I: a new plan starts at its own position, not the last chapter's

    @Test("loading another chapter does not inherit the previous chapter's position toward the prefetch threshold")
    func loadingAnotherChapterDoesNotInheritListeningPosition() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(segmentDurations: [90, 90])
        defer { fixture.cleanUp() }
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)

        // Chapter 1 played well past half: its successor was earned.
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        await player.seek(to: 170)

        // The listener taps Listen on chapter 3 instead, from its start. What
        // `AudioPlayerModel.play` runs right after the load must not buy
        // chapter 4: not a second of chapter 3 has been heard.
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 3)
        #expect(await player.savedGlobalTimeForTest == 0, "the new chapter kept the old chapter's position")
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 4) == 0, "chapter 4 was bought on chapter 1's listening")

        // Earned in chapter 3 itself, it is bought once.
        await player.seek(to: 100)
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 4) == 1)

        await player.stopForSessionBoundary()
    }

    @Test("an auto-advance does not buy the chapter after next until the new chapter's threshold")
    func autoAdvanceDoesNotPrefetchBeforeNewChapterThreshold() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(segmentDurations: [90, 90])
        defer { fixture.cleanUp() }
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)

        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        await player.seek(to: 175)
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 2) == 1)

        // Chapter 1 ends and chapter 2 (already held) starts from its top.
        await player.handleChapterEndForTest()
        #expect(await player.currentState.plan?.chapterNumber == 2)
        // The chained prefetch the advance spawns, and the one the model runs:
        // neither may buy chapter 3 on chapter 1's final position.
        await player.prefetchNextChapter()
        for _ in 0..<500 { await Task.yield() }
        #expect(await repository.fetches(chapter: 3) == 0, "chapter 3 was bought on chapter 1's listening")

        // Past chapter 2's own threshold it is bought once.
        await player.seek(to: 100)
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 3) == 1)

        await player.stopForSessionBoundary()
    }

    // MARK: - J: automatic paths never repeat a plan GET inside 60 s

    @Test("automatic paths never refetch the same plan within 60 s")
    func automaticPathsNeverRefetchSamePlanWithin60s() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(segmentDurations: [60, 60])
        defer { fixture.cleanUp() }
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)

        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        // Past the threshold, so the prefetch is earned — once.
        await player.seek(to: 100)
        await player.prefetchNextChapter()
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 2) == 1, "the next chapter was bought twice")

        // Two item failures of the expiry shape, back to back: the first may
        // refetch; the second lands inside the window and must not.
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        await player.handleItemFailure(error: expiry)
        await player.handleItemFailure(error: expiry)
        // One explicit load plus at most one automatic refetch.
        #expect(await repository.fetches(chapter: 1) == 2, "expiry recovery refetched inside the window")

        await player.stopForSessionBoundary()
    }

    // MARK: - The threshold, reached by listening

    @Test("the time observer buys the next plan once, when the listener passes the threshold")
    func nextPlanIsPrefetchedOnceListenerPassesThreshold() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(segmentDurations: [90, 90])
        defer { fixture.cleanUp() }
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)

        // Before the threshold the observer's tick buys nothing.
        await player.startNextChapterPrefetchIfEarned()
        for _ in 0..<200 { await Task.yield() }
        #expect(await repository.fetches(chapter: 2) == 0)

        // Half-way: every later tick is the same chapter, so one GET in all.
        await player.seek(to: 95)
        for _ in 0..<5 { await player.startNextChapterPrefetchIfEarned() }
        var turns = 0
        while await repository.fetches(chapter: 2) == 0, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        for _ in 0..<200 { await Task.yield() }
        #expect(await repository.fetches(chapter: 2) == 1)

        await player.stopForSessionBoundary()
    }

    @Test("the threshold is half the chapter or its last minute, whichever comes first")
    func thresholdIsHalfOrLastMinute() async throws {
        // 300 s: half (150 s) comes before the last minute (240 s).
        // 90 s: the last minute (from 30 s) comes before half (45 s).
        // 50 s: no last minute distinct from the whole chapter, so half-way —
        // a short chapter does not buy the next one the moment it loads.
        struct Case { let durations: [Double]; let before: Double; let after: Double }
        let cases = [
            Case(durations: [150, 150], before: 149, after: 150),
            Case(durations: [45, 45], before: 29, after: 30),
            Case(durations: [25, 25], before: 24, after: 25),
        ]
        for entry in cases {
            let fixture = try AudioTransportFixtures.silentPlan(segmentDurations: entry.durations)
            defer { fixture.cleanUp() }
            let player = AudioPlayer(repository: CountingAudioPlanRepository(plan: fixture.plan))
            try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
            await player.seek(to: entry.before)
            #expect(await player.hasEarnedNextChapterPrefetch == false, "\(entry.durations) at \(entry.before)")
            await player.seek(to: entry.after)
            #expect(await player.hasEarnedNextChapterPrefetch, "\(entry.durations) at \(entry.after)")
            await player.stopForSessionBoundary()
        }
    }

    // MARK: - The window, measured on the injected clock

    @Test("the automatic cap releases after 60 s and a failed prefetch is not retried inside it")
    func capReleasesAfterWindow() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(segmentDurations: [60, 60])
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository, now: { clock.now })
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        await player.seek(to: 100)

        // A prefetch that fails leaves nothing held — and is not re-sent at once.
        await repository.setFailure(URLError(.badServerResponse))
        await player.prefetchNextChapter()
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 2) == 1)
        clock.advance(59)
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 2) == 1, "re-sent inside the 60 s window")
        clock.advance(2)
        await repository.setFailure(nil)
        await player.prefetchNextChapter()
        #expect(await repository.fetches(chapter: 2) == 2, "the window never released")

        // Recovery, on the same clock: one refetch, a refusal inside the window,
        // and a refetch again once it has passed.
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        await player.handleItemFailure(error: expiry)
        await player.handleItemFailure(error: expiry)
        #expect(await repository.fetches(chapter: 1) == 2)
        clock.advance(61)
        await player.handleItemFailure(error: expiry)
        #expect(await repository.fetches(chapter: 1) == 3)

        await player.stopForSessionBoundary()
    }

    // MARK: - A refresh that fails (CL-084)

    @Test("a failed refresh surfaces without raw text and no automatic refetch follows it")
    func failedRefreshSurfacesAndStopsAutomaticRefetch() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository, now: { clock.now })
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        #expect(await player.awaitSubscriberForTest())

        let raw = "The operation couldn’t be completed. (Internal 500 raw detail)"
        await repository.setFailure(NSError(
            domain: "com.example.server", code: 500,
            userInfo: [NSLocalizedDescriptionKey: raw]
        ))
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        await player.handleItemFailure(error: expiry)
        #expect(await repository.fetches(chapter: 1) == 2)

        // Well past the window, and still nothing automatic: it already failed.
        clock.advance(600)
        await player.handleItemFailure(error: expiry)
        #expect(await repository.fetches(chapter: 1) == 2, "a failed refresh was retried automatically")

        // The listener's own Try again re-opens it.
        await repository.setFailure(nil)
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        #expect(await repository.fetches(chapter: 1) == 3)
        await player.handleItemFailure(error: expiry)
        #expect(await repository.fetches(chapter: 1) == 4)

        await player.stopForSessionBoundary()
        let seen = await collected.value
        let failures = seen.filter { $0.hasPrefix("error:") }
        #expect(failures.count >= 2)
        #expect(failures.allSatisfy { !$0.contains("Internal 500 raw detail") })
        #expect(failures.allSatisfy { !$0.contains("Could not refresh audio:") })
    }

    // MARK: - expiresAt (CL-084, invariant 18)

    @Test("a connectivity failure refetches only once the plan's URLs have expired")
    func connectivityFailureRefetchesOnlyAfterExpiry() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = CountingAudioPlanRepository(
            plan: fixture.plan, expiresAt: clock.now.addingTimeInterval(3_600)
        )
        let player = AudioPlayer(repository: repository, now: { clock.now })
        try await player.loadChapter(bookId: Self.bookId, chapterNumber: 1)
        let lost = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)

        // Before `expiresAt`: offline, zero plan GETs.
        clock.advance(3_599)
        await player.handleItemFailure(error: lost)
        #expect(await repository.fetches(chapter: 1) == 1)

        // At `expiresAt` the URLs are dead whatever the link does: refetch.
        clock.advance(1)
        await player.handleItemFailure(error: lost)
        #expect(await repository.fetches(chapter: 1) == 2)

        await player.stopForSessionBoundary()
    }
}
