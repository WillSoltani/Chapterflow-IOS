import CoreKit
import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import ReaderFeature

// WP-READTIME-01 — the two claims that decide whether reading time is honest.
//
// The deployed `POST /book/me/reading-sessions` performs an unconditional
// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
// and reads no `Idempotency-Key`, so the server cannot protect the reader from
// either failure mode. Both are the client's job, and they pull in opposite
// directions:
//
//  1. every measured interval reaches the wire AT MOST once — a second owner
//     measuring the same wall clock bills the reader twice;
//  2. every measured interval reaches the wire or durable storage AT LEAST once
//     — a teardown that drops what it already claimed loses reading the reader
//     really did.
//
// WP-READER-02 (`ReadingSessionController`) and WP-CONTRACT-03
// (`ReadingSessionAccrual` + `ReadingTimeHandOff`) each solved one half against
// its own model of the reader. Merged, exactly one owner drives posts and it is
// built on the accrual, so these two tests are the merge's load-bearing proof.

@Suite("Single reading-time owner", .serialized)
@MainActor
struct SingleReadingTimeOwnerTests {

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private func makeLoadedModel(
        repo: FakeReaderRepository,
        clock: Clock,
        permit: SessionWorkPermit = SessionWorkPermit()
    ) async -> ReaderModel {
        let suite = "SingleReadingTimeOwnerTests.\(UUID().uuidString)"
        let model = ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repo,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            workPermit: permit
        )
        model.readingClock = { clock.now }
        model.scrollSaveDelay = .zero
        // No periodic tick: every post below is caused by an explicit event, so
        // an extra one is a second producer and not a timing artefact.
        model.readingTimeReportInterval = .seconds(600)
        model.load()
        await waitUntil(timeout: .seconds(5)) { !repo.startSessionCalls.isEmpty }
        return model
    }

    // MARK: - At most once

    @Test("thirty seconds of reading is billed as thirty seconds, by one owner")
    func oneIntervalIsPostedExactlyOnce() async {
        // RED if a second owner drives posts. Two owners each measure the same
        // wall-clock stretch against their own accrual, so the reader is billed
        // 60 s for 30 s of reading and the wire sees the interval twice. That is
        // the exact regression this work package exists to prevent, and the
        // reason `ReaderModel` keeps no accrual, no heartbeat loop and no
        // hand-off of its own: `ReadingSessionController` owns all three.
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        await model.sendReadingIncrement()

        // The heartbeat took the whole measured interval, so teardown has nothing
        // left to send — but it still closes the session, exactly once.
        model.onDisappear()
        await model.session.settle()

        #expect(repo.postedDeltasMs == [30_000])
        #expect(repo.totalReportedMs == 30_000)
        #expect(repo.outboxEnqueues.isEmpty)
        #expect(model.unconfirmedReadingMs == 0)
        // One owner means one lifecycle pair. A second producer shows up here as
        // a second open or a second close of the same sitting.
        #expect(repo.startSessionCalls.count == 1)
        #expect(repo.endSessionCalls.count == 1)
        #expect(repo.endSessionCalls.first?.deltaMs == nil)
    }

    @Test("a whole sitting is billed once across heartbeats, a re-load and teardown")
    func aSittingIsNeverBilledTwice() async {
        // The same claim over the paths that historically each grew their own
        // producer: a periodic heartbeat, a re-entrant `load()`, backgrounding,
        // and teardown. 12 + 8 + 5 = 25 s were read; 25 s are billed.
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)

        clock.advance(12)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        await model.sendReadingIncrement()

        // Re-entrant load: the previous window is closed and reported once.
        clock.advance(8)
        model.load()
        await waitUntil(timeout: .seconds(5)) { repo.endSessionCalls.count == 1 }
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }

        clock.advance(5)
        model.didScrollToBlock(2, blockCount: 10, chapterId: "ch-ah-1")
        model.onEnterBackground()
        await model.session.settle()

        // Repeated teardown: SwiftUI can deliver both, and neither may re-bill.
        model.onDisappear()
        model.onDisappear()
        await model.session.settle()

        #expect(repo.totalReportedMs == 25_000)
        #expect(repo.postedDeltasMs == [12_000, 8_000, 5_000])
        #expect(repo.outboxEnqueues.isEmpty)
        #expect(model.unconfirmedReadingMs == 0)
    }

    // MARK: - At least once

    @Test("an interval claimed at teardown is never dropped, even as the reader is released")
    func claimedIntervalSurvivesTeardown() async {
        // RED if the surviving owner drops what it claimed. Teardown takes the
        // interval OUT of the accrual synchronously — nothing will ever offer it
        // again — and `.onDisappear` fires exactly when the model is being
        // released, so a path that asks `guard let self` there loses measured
        // reading silently. Here the server refuses the post, which forces the
        // hand-off all the way to the durable outbox, and the model is dropped
        // before the hand-off has run a single line.
        let clock = Clock()
        let repo = FakeReaderRepository()
        repo.acceptsIncrements = false          // offline / server refused
        var strongModel: ReaderModel? = await makeLoadedModel(repo: repo, clock: clock)
        weak let released = strongModel

        clock.advance(30)
        strongModel?.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        // Let the load- and scroll-time tasks that hold the model finish, so this
        // test holds the only remaining reference.
        await waitUntil(timeout: .seconds(5)) { strongModel?.navModel != nil }
        await waitUntil(timeout: .seconds(5)) {
            repo.loadScrollPosition(bookId: "atomic-habits", chapterNumber: 1) == 1
        }

        strongModel?.onDisappear()
        // Drop the ONLY reference, on the same main-actor turn that scheduled the
        // hand-off — so it has not run a single line yet. Nothing here holds the
        // model, the controller, or the hand-off: whatever answers for the
        // claimed interval has to keep itself alive, because the reader is gone.
        strongModel = nil
        #expect(released == nil, "the reader model must be releasable the moment the reader is popped")

        await waitUntil(timeout: .seconds(5)) { !repo.outboxEnqueues.isEmpty }

        // The server refused it, so the outbox owns it — once, at its measured
        // size, carrying the instant it ENDED so a drain tomorrow still lands on
        // the day it was read (`…/reading-sessions/route.ts:56-60`).
        #expect(repo.outboxEnqueues.map(\.deltaMs) == [30_000])
        #expect(repo.outboxEnqueues.first?.bookId == "atomic-habits")
        #expect(repo.outboxEnqueues.first?.chapterId == "ch-ah-1")
        let occurredAt = repo.outboxEnqueues.first?.occurredAt
        #expect(occurredAt == Date(timeIntervalSince1970: 1_700_000_030))
        // Offered to the server exactly once as well: claimed time is answered
        // for once, never both transmitted and re-queued.
        #expect(repo.postedDeltasMs == [30_000])
    }

    @Test("nothing measured is lost when neither the server nor the outbox will take it")
    func claimedIntervalIsKeptWhenNothingAcceptsIt() async {
        // The other end of "at least once": when the interval can be neither
        // transmitted nor persisted, it is kept rather than reported as recorded.
        // Silently clearing it here is the same data loss as dropping the claim.
        let clock = Clock()
        let repo = FakeReaderRepository()
        repo.acceptsIncrements = false
        repo.acceptsOutboxEnqueue = false
        let model = await makeLoadedModel(repo: repo, clock: clock)

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        model.onDisappear()
        await model.session.settle()

        #expect(repo.outboxEnqueues.map(\.deltaMs) == [30_000])
        #expect(model.unconfirmedReadingMs == 30_000)
    }

    @Test("reading measured before sign-out reaches the outbox through the reader's own teardown")
    func signOutTeardownPersistsThroughTheWiredPath() async {
        // RED if the out-of-scope hand-off is only reachable from tests. Once the
        // permit is invalidated, `SessionWorkPermit.begin()` throws, so every
        // production exit path — `onDisappear`, `onEnterBackground`, a re-entrant
        // `load()` — used to return BEFORE it ended the session. The controller
        // was then released still holding the claimed interval: never
        // transmitted (correct) and never written to the outbox (the loss this
        // package exists to prevent). Driving `controller.end(ticket:)` directly
        // cannot catch that; only the wired path can.
        let clock = Clock()
        let repo = FakeReaderRepository()
        let permit = SessionWorkPermit()
        let model = await makeLoadedModel(repo: repo, clock: clock, permit: permit)

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")

        // Account A signs out, then the reader is popped.
        permit.invalidate()
        model.onDisappear()
        await model.session.settle()

        // Nothing on the wire: it would be attributed to whoever signs in next.
        #expect(repo.postedDeltasMs.isEmpty)
        #expect(repo.endSessionCalls.isEmpty)
        // But recorded, at its measured size, in account A's own outbox — which
        // drains when account A signs back in.
        #expect(repo.outboxEnqueues.map(\.deltaMs) == [30_000])
        #expect(model.unconfirmedReadingMs == 0)

        // SwiftUI can deliver teardown twice, and a backgrounded scene delivers
        // its own. Neither may enqueue the same thirty seconds again.
        model.onDisappear()
        model.onEnterBackground()
        await model.session.settle()
        #expect(repo.outboxEnqueues.count == 1)
    }
}
