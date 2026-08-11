import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import AIFeature

// WP-AUDIO-02 — which reading DAY an increment lands on.
//
// `POST /book/me/reading-sessions` buckets by `occurredAt`
// (`app/app/api/book/me/reading-sessions/route.ts:56-60`) and falls back to
// server NOW when the key is absent. The live audio post used to send a bare
// duration, so the day was whatever day the request happened to arrive on —
// and because the accrual banks a refused interval for up to 24 h and re-offers
// it verbatim, "whenever it arrives" can be the next morning. The outbox replay
// already carried the instant; the live path did not.

@MainActor
@Suite("Listening reading-day attribution")
struct ListeningReadingDayTests {

    @Test("a live post carries the instant the interval ended")
    func livePostCarriesOccurredAt() async throws {
        // The deployed route buckets by `occurredAt`
        // (`app/app/api/book/me/reading-sessions/route.ts:56-60`) and defaults
        // to server NOW when the key is absent. The live producer used to send
        // nothing, so the reading day was whatever day the request happened to
        // arrive on.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        clock.advance(30)
        let ended = clock.now
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        #expect(await repository.postedListeningSeconds == [30.0])
        #expect(await repository.postedOccurredAt == [ended])

        await model.stopForSessionBoundary()
    }

    @Test("a retry across midnight is still credited to the day it was listened to")
    func retryKeepsTheOriginalInstant() async throws {
        // The accrual re-offers a refused interval VERBATIM — same token, same
        // milliseconds — for up to 24 h (`maxBankedMs`). Listening measured at
        // 23:58 whose post fails and succeeds at 00:05 must not move to the
        // next day: the instant travels with the interval, not with the attempt.
        let clock = AudioListeningClock()
        let repository = FailFirstPostRepository()
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        try await model.player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        AudioListeningHarness.beginSession(model)

        clock.advance(30)
        let ended = clock.now
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        // Refused, so still owed.
        #expect(model.listeningAccrual.unconfirmedMs == 30_000)

        // Seven minutes later — and on the other side of midnight, as far as
        // the server's day bucket is concerned.
        clock.advance(420)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        let delivered = await repository.deliveries
        #expect(delivered.count == 2)
        #expect(delivered.map(\.seconds) == [30.0, 30.0])
        // Both attempts name the moment the listening ENDED, not the moment
        // they were sent.
        #expect(delivered.map(\.occurredAt) == [ended, ended])
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }
}

// MARK: - Doubles

/// Refuses the first delivery and accepts every one after it — the ordinary
/// shape of a flaky link, and the shape that used to move an increment onto the
/// wrong reading day.
private actor FailFirstPostRepository: AudioRepository {
    private let base = FakeAudioRepository()
    private var hasRefused = false

    struct Delivery: Sendable, Equatable {
        let seconds: Double?
        let occurredAt: Date?
    }

    /// Every attempt that reached this repository, refused ones included: the
    /// instant an attempt CARRIES is the thing under test, so a counter of
    /// successes could not see the defect.
    private(set) var deliveries: [Delivery] = []

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        try await base.fetchPlan(bookId: bookId, chapterNumber: chapterNumber)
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
        deliveries.append(
            Delivery(
                seconds: Double(increment.deltaMs) / 1000,
                occurredAt: increment.occurredAt
            )
        )
        if !hasRefused {
            hasRefused = true
            throw URLError(.networkConnectionLost)
        }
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
