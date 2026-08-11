import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import AIFeature

// WP-AUDIO-02 — listening time is as durable as reading time.
//
// The drift ledger entry this closes (audio-sessions.post, dimension
// `durability`): "measured listening lives only in
// AudioPlayerModel.listeningAccrual, an in-memory value; an increment the server
// did not accept has no durable owner… a commute listened to in airplane mode
// records zero minutes."
//
// The rules these tests hold the implementation to are the reading side's, and
// they are not interchangeable with "the row got written":
//  • a claimed interval LEAVES the accrual, so the live path can never send it
//    again — the deployed route adds every delivery it receives
//    (`app/app/api/book/_lib/book-metrics-repo.ts:111`);
//  • an interval another sender is still transmitting is NOT claimed;
//  • a refusal is not a success: the time comes back to the bank rather than
//    being reported recorded;
//  • the row identity is per player instance, because the accrual's token
//    counter restarts at 1 and a shared literal would collide across sittings;
//  • the account boundary records account A's time under account A, and posts
//    nothing.

@MainActor
@Suite("Listening durability", .serialized)
struct ListeningDurabilityTests {

    // MARK: - The app-kill loss

    @Test("listening measured but unaccepted becomes durable when the app backgrounds")
    func backgroundFlushMakesMeasuredListeningDurable() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        // 30 s listened, nothing offered yet (the heartbeat is 30 s away and the
        // link may be down anyway).
        clock.advance(30)
        #expect(await repository.sessionEventCount == 0)

        // The listener locks the phone; audio keeps playing, and the system may
        // kill the process at any point from here.
        await model.persistUnpostedListening()

        let rows = await repository.durableListeningRows
        #expect(rows.count == 1)
        #expect(rows.first?.deltaMs == 30_000)
        #expect(rows.first?.bookId == "b-atomic-habits")
        #expect(rows.first?.chapterNumber == 1)
        // Claimed means gone from the bank: the live path cannot also send it.
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        // And measurement continues — backgrounded playback is still listening.
        clock.advance(20)
        model.handle(.playingChanged(false))
        #expect(model.listeningAccrual.unconfirmedMs == 20_000)

        await model.stopForSessionBoundary()
    }

    @Test("a refused outbox keeps the time banked instead of reporting it recorded")
    func refusedEnqueueKeepsTimeBanked() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        await repository.setRefusesDurableListening(true)
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)
        clock.advance(45)

        await model.persistUnpostedListening()

        #expect(await repository.durableListeningRows.isEmpty)
        // Nothing took it, so it is still owed to the listener.
        #expect(model.listeningAccrual.unconfirmedMs == 45_000)

        await model.stopForSessionBoundary()
    }

    @Test("a repeated flush of the same interval is one row, not two increments")
    func repeatedFlushIsIdempotent() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)
        clock.advance(30)

        await model.persistUnpostedListening()
        // Backgrounded again with nothing new measured.
        await model.persistUnpostedListening()

        #expect(await repository.durableListeningRows.count == 1)

        await model.stopForSessionBoundary()
    }

    // MARK: - Row identity

    @Test("two sittings cannot collide on one row identity")
    func rowIdentityIsPerPlayerInstance() async throws {
        // Both accruals mint token 1 for their first interval. A shared literal
        // (`"local"`, the book id, a per-chapter session id) would make these two
        // rows the SAME row: the second insert finds the first, reports durable,
        // and 30 s of real listening is dropped while being counted as recorded.
        let repository = FakeAudioRepository()
        for _ in 0..<2 {
            let clock = AudioListeningClock()
            let model = try await AudioListeningHarness.makeLoadedModel(
                clock: clock, repository: repository
            )
            AudioListeningHarness.beginSession(model)
            clock.advance(30)
            await model.persistUnpostedListening()
            await model.stopForSessionBoundary()
        }

        let rows = await repository.durableListeningRows
        #expect(rows.count == 2)
        #expect(rows.map(\.token) == [1, 1])
        #expect(Set(rows.map(\.mutationId)).count == 2)
    }

    // MARK: - Exactly once

    @Test("the interval on the wire is not claimed, and is recorded once when it fails")
    func inFlightIntervalIsNeitherStolenNorLost() async throws {
        let clock = AudioListeningClock()
        let repository = RefusingPostRepository()
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        try await model.player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        model.handle(.planLoaded(
            .makeFake(bookId: "b-atomic-habits", chapterNumber: 1),
            AudioTimeline(durations: [10, 20])
        ))
        AudioListeningHarness.beginSession(model)

        // 30 s measured and handed to a sender that is now blocked on the wire.
        clock.advance(30)
        model.postAccruedListening("heartbeat")
        await repository.waitUntilPostStarts()
        #expect(model.listeningAccrual.isTransmitting)

        // 15 s more accrue BEHIND the stuck post, and the app backgrounds.
        clock.advance(15)
        await model.persistUnpostedListening()

        // Only the disjoint 15 s were claimed: stealing the transmitting 30 s
        // would put the same delta on the wire twice.
        let afterFlush = await repository.durableListeningRows
        #expect(afterFlush.map(\.deltaMs) == [15_000])

        // The post now fails. Its interval has nowhere to be re-banked, so its
        // sender records it durably — exactly once, under its own token.
        await repository.releasePost()
        await model.awaitSessionPosts()

        let rows = await repository.durableListeningRows
        #expect(rows.map(\.deltaMs) == [15_000, 30_000])
        #expect(Set(rows.map(\.mutationId)).count == 2)
        // Nothing was left claiming to be owed after both were recorded.
        #expect(model.listeningAccrual.unconfirmedMs == 0)
        // And nothing about this reached the server as an accepted increment.
        #expect(await repository.acceptedSeconds.isEmpty)

        await model.stopForSessionBoundary()
    }

    // MARK: - Account boundary

    @Test("a finalized boundary records the leaving account's time without posting it")
    func boundaryPersistsWithoutTransmitting() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)
        clock.advance(30)

        await model.stopForSessionBoundary()

        // Recorded for account A, in account A's own outbox…
        let rows = await repository.durableListeningRows
        #expect(rows.map(\.deltaMs) == [30_000])
        // …and NOT transmitted: a request made now would carry account B's
        // credentials.
        #expect(await repository.sessionEventCount == 0)
        // Nothing is left in memory that a later account could post.
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        // A stopped model measures nothing further, whatever it is told.
        clock.advance(600)
        model.handle(.playingChanged(true))
        clock.advance(600)
        model.handle(.playingChanged(false))
        #expect(model.listeningAccrual.unconfirmedMs == 0)
        #expect(model.hasRetainedSessionWorkForTest == false)
    }

    // MARK: - The durable store itself

    @Test("the live repository writes one account-scoped, deterministically-keyed row")
    func liveRepositoryWritesAccountScopedRow() async throws {
        let context = SharedAITestStore.freshContext()
        let repository = LiveAudioRepository(
            client: UnusedAPIClient(),
            container: SharedAITestStore.container,
            accountID: "account-a"
        )
        let post = ReadingSessionAccrual.PendingPost(
            token: 7,
            deltaMs: 42_000,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let first = await repository.enqueueUnpostedListeningSession(
            bookId: "b-atomic-habits", chapterNumber: 3, sessionId: "player-1", post: post
        )
        // Re-offered — a repeated background flush, or a relaunch replaying the
        // same accrual token. The route is an unconditional ADD, so a second row
        // would be a second charge.
        let second = await repository.enqueueUnpostedListeningSession(
            bookId: "b-atomic-habits", chapterNumber: 3, sessionId: "player-1", post: post
        )

        #expect(first)
        #expect(second)
        let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.kind == .listeningSession)
        #expect(row.userId == "account-a")
        #expect(row.mutationId == "audio-session:b-atomic-habits:3:player-1:7")
        #expect(row.status == .pending)

        // The payload is replayable verbatim: the increment and the instant it
        // ENDED, which is what keeps a drained row on the day it was listened to.
        struct Payload: Decodable {
            let event: String
            let bookId: String
            let chapterNumber: Int
            let sessionId: String
            let deltaMs: Int
            let occurredAt: Date
        }
        let payload = try row.decodePayload(as: Payload.self)
        #expect(payload.deltaMs == 42_000)
        #expect(payload.chapterNumber == 3)
        #expect(payload.bookId == "b-atomic-habits")
        #expect(payload.sessionId == "player-1")
        #expect(payload.occurredAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(payload.event == "handoff")
    }

    @Test("a repository with no store, or no account, refuses rather than claiming durability")
    func liveRepositoryFailsClosedWithoutAStoreOrAccount() async {
        let post = ReadingSessionAccrual.PendingPost(
            token: 1, deltaMs: 1_000, occurredAt: Date()
        )
        let storeless = LiveAudioRepository(client: UnusedAPIClient())
        #expect(
            await storeless.enqueueUnpostedListeningSession(
                bookId: "b", chapterNumber: 1, sessionId: "player-1", post: post
            ) == false
        )
        // A row written under a placeholder identity is a row no account's drain
        // would ever claim, so it is refused instead (AGENTS §9).
        let anonymous = LiveAudioRepository(
            client: UnusedAPIClient(),
            container: SharedAITestStore.container,
            accountID: ""
        )
        #expect(
            await anonymous.enqueueUnpostedListeningSession(
                bookId: "b", chapterNumber: 1, sessionId: "player-1", post: post
            ) == false
        )
    }
}

// MARK: - Doubles

/// An `APIClientProtocol` that must never be called: these tests exercise the
/// durable path, and a transmission here would be the defect.
private struct UnusedAPIClient: APIClientProtocol {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        Issue.record("the durable path must not transmit")
        throw CancellationError()
    }
}

/// A repository whose listening post BLOCKS until released and then fails,
/// which is what a dead link looks like: nothing reached the server, so the
/// increment is provably unrecorded and must be answered for locally.
private actor RefusingPostRepository: AudioRepository {
    private let base = FakeAudioRepository()
    private(set) var acceptedSeconds: [Double] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private var isReleased = false

    var durableListeningRows: [FakeAudioRepository.DurableListeningRow] {
        get async { await base.durableListeningRows }
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        try await base.fetchPlan(bookId: bookId, chapterNumber: chapterNumber)
    }

    func downloadSegment(
        remoteURL: URL, segmentId: String, to directory: URL
    ) async throws -> URL {
        try await base.downloadSegment(remoteURL: remoteURL, segmentId: segmentId, to: directory)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: ReadingSessionIncrement
    ) async throws {
        hasStarted = true
        let waiters = startWaiters
        startWaiters.removeAll(keepingCapacity: false)
        waiters.forEach { $0.resume() }
        if !isReleased {
            await withCheckedContinuation { continuation in releaseWaiter = continuation }
        }
        throw AppError.offline
    }

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await base.enqueueUnpostedListeningSession(
            bookId: bookId, chapterNumber: chapterNumber, sessionId: sessionId, post: post
        )
    }

    func waitUntilPostStarts() async {
        if hasStarted { return }
        await withCheckedContinuation { continuation in startWaiters.append(continuation) }
    }

    func releasePost() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
