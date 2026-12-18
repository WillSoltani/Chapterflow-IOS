import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import ReaderFeature

// WP-CONTRACT-03 round 2, finding 3 — offline reading time must be DURABLE.
//
// `ReadingSessionAccrual` is a plain stored property of `ReaderModel`, which is
// itself `@State` per reader push (`AppFeature/ReadingFlowView.swift:63`).
// Before this fix nothing in production ever built a `ReadingSessionPayload` or
// enqueued `kind: .readingSession`, so `SyncDispatch.dispatchReadingSession` was
// dead code: a session read offline was measured, banked, then discarded when
// the view was popped. The user recorded zero minutes.
//
// These tests drive the REAL chain: ReaderModel teardown →
// LiveReaderRepository.enqueueUnpostedReadingSession → a real PendingMutation
// row → a real SyncEngine drain → the real `postReadingSessionEvent` wire.

@Suite("Durable reading time", .serialized)
@MainActor
struct DurableReadingTimeTests {

    // MARK: - Durability

    @Test("reading time the server refused survives teardown as one outbox row")
    func bankedTimeIsEnqueuedOnTeardown() async throws {
        let container = try makeContainer()
        let clock = Clock()
        let start = clock.now

        _ = await readOfflineThenTearDown(container: container, clock: clock, seconds: 45)
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 1 }

        let rows = try readingRows(container)
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.userId == "account-a")
        let payload = try row.decodePayload(as: ReadingSessionPayload.self)
        #expect(payload.deltaMs == 45_000)
        #expect(payload.bookId == "atomic-habits")
        #expect(payload.chapterId == "ch-ah-1")
        // The moment the interval ENDED, not the moment the outbox drains —
        // this is what keeps the post on the day it was read
        // (`…/reading-sessions/route.ts:56-60`).
        let occurredAt = try #require(payload.occurredAt)
        #expect(abs(occurredAt.timeIntervalSince(start.addingTimeInterval(45))) < 0.001)
    }

    @Test("the drained row posts the measured increment exactly once")
    func drainPostsOnceAndDoesNotDoubleCredit() async throws {
        let container = try makeContainer()
        let clock = Clock()
        let start = clock.now

        _ = await readOfflineThenTearDown(container: container, clock: clock, seconds: 45)
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 1 }

        let client = RecordingClient()
        let engine = SyncEngine(apiClient: client, container: container)
        await engine.drainAndWait(userId: "account-a")

        let bodies = await client.bodies
        #expect(bodies.count == 1)
        let firstBody = try #require(bodies.first)
        let wire = try #require(
            try JSONSerialization.jsonObject(with: firstBody) as? [String: Any]
        )
        #expect(wire["deltaMs"] as? Int == 45_000)
        #expect(wire["bookId"] as? String == "atomic-habits")
        let occurredAt = try #require(wire["occurredAt"] as? String)
        let parsed = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(occurredAt)
        #expect(abs(parsed.timeIntervalSince(start.addingTimeInterval(45))) < 0.001)

        // The route is an unconditional `ADD totalActiveMs :delta`
        // (`book-metrics-repo.ts:111`), so a replayed drain must transmit
        // nothing: the applied row is gone.
        #expect(try readingRows(container).isEmpty)
        await engine.drainAndWait(userId: "account-a")
        #expect(await client.bodies.count == 1)
    }

    // MARK: - Row identity

    @Test("two sittings with no server session identity keep separate outbox rows")
    func sittingsWithoutServerSessionIdentityDoNotCollide() async throws {
        // The deployed route issues no session identity
        // (`…/reading-sessions/route.ts:143-146` returns no sessionId), so the
        // reader can be left with none of the server's. Each sitting then banks
        // its FIRST interval, which its accrual numbers token 1 — the counter
        // restarts per reader model — for the same book and chapter.
        //
        // With a shared constant standing in for the missing identity both rows
        // are keyed `reading-session:atomic-habits:ch-ah-1:<constant>:1`. The
        // second insert finds the first row, answers "durable", and the second
        // sitting's reading is dropped while being counted as recorded. The
        // identity is now per reader model, so the two rows are distinct.
        let container = try makeContainer()
        let clock = Clock()

        _ = await readOfflineThenTearDown(
            container: container, clock: clock, seconds: 30, serverSessionId: nil
        )
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 1 }

        _ = await readOfflineThenTearDown(
            container: container, clock: clock, seconds: 20, serverSessionId: nil
        )
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 2 }

        let rows = try readingRows(container)
        #expect(rows.count == 2)
        // Two DIFFERENT durable identities, not one row silently reused.
        #expect(Set(rows.map(\.mutationId)).count == 2)
        let deltas = try rows.map { try $0.decodePayload(as: ReadingSessionPayload.self) }
            .compactMap(\.deltaMs)
        #expect(Set(deltas) == Set([30_000, 20_000]))
        #expect(deltas.reduce(0, +) == 50_000)

        // And both sittings reach the wire, once each.
        let client = RecordingClient()
        let engine = SyncEngine(apiClient: client, container: container)
        await engine.drainAndWait(userId: "account-a")
        let wireDeltas = try await client.bodies.map { body -> Int in
            let wire = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            return wire?["deltaMs"] as? Int ?? 0
        }
        #expect(wireDeltas.count == 2)
        #expect(wireDeltas.reduce(0, +) == 50_000)
        #expect(try readingRows(container).isEmpty)
    }

    // MARK: - Surviving the model

    @Test("the hand-off banks the claimed interval even after the model is released")
    func handOffSurvivesModelDeallocation() async throws {
        // Teardown CLAIMS the interval out of the accrual synchronously — the
        // bank no longer holds it and will never offer it again. Whatever
        // answers for that claim therefore must not be conditional on the model
        // still existing, and `.onDisappear` fires exactly when it does not:
        // the reader is being popped. A `guard let self` there dropped the
        // claim and the measured time vanished.
        let container = try makeContainer()
        let clock = Clock()
        let start = clock.now
        let release = OneShotGate()

        var loaded: (model: ReaderModel, content: FakeReaderRepository)? = await readOffline(
            container: container,
            clock: clock,
            seconds: 45,
            // Zero debounce so the scroll-position save — which captures the
            // model strongly — is finished before the reader is popped.
            scrollSaveDelay: .zero,
            beforeEndSession: { [release] in await release.wait() }
        )
        let content = try #require(loaded?.content)
        weak var deallocated = loaded?.model

        // Every load- and scroll-time task holds the model strongly while it
        // runs. Let them all finish, so this test holds the ONLY reference.
        await waitUntil(timeout: .seconds(5)) { loaded?.model.navModel != nil }
        await waitUntil(timeout: .seconds(5)) {
            content.loadScrollPosition(bookId: "atomic-habits", chapterNumber: 1) == 1
        }

        loaded?.model.onDisappear()
        // Hold the SESSION, not the model: the hand-off is answered for by the
        // reading-session controller and the value it carries, and neither
        // reaches back into the reader model.
        let session = try #require(loaded?.model.session)

        // Drop that only reference. This test and the hand-off are both on the
        // main actor and the main actor has not been yielded since
        // `onDisappear()`, so the hand-off task has NOT executed a single line
        // yet — the reader is gone before it starts.
        loaded = nil
        #expect(deallocated == nil, "the model must be releasable the moment the reader is popped")

        // Now let it run to completion. No wall-clock sleep decides the ordering.
        release.open()
        await session.settle()

        let rows = try readingRows(container)
        #expect(rows.count == 1)
        let payload = try #require(try rows.first?.decodePayload(as: ReadingSessionPayload.self))
        #expect(payload.deltaMs == 45_000)
        #expect(payload.bookId == "atomic-habits")
        #expect(payload.chapterId == "ch-ah-1")
        let occurredAt = try #require(payload.occurredAt)
        #expect(abs(occurredAt.timeIntervalSince(start.addingTimeInterval(45))) < 0.001)
    }

    @Test("a hanging heartbeat and the bank behind it both survive teardown, once")
    func hangingPostAndBankBehindItBothSurviveTeardown() async throws {
        // The slow-link case. A heartbeat claims interval #1 and the request
        // hangs; the reader keeps reading, so the bank grows BEHIND a post that
        // is on the wire. Then they tap back.
        //
        // Teardown may not re-send the hanging interval — the deployed route is
        // an unconditional ADD (`book-metrics-repo.ts:111`) — but the bank is on
        // no wire, so it must leave with the hand-off; and when the hanging post
        // finally fails there is no accrual left to retry it, so it has to be
        // recorded durably rather than handed back to a deallocating model.
        // Both silently lost the user's minutes before this fix.
        let container = try makeContainer()
        let clock = Clock()
        let start = clock.now
        let hang = OneShotGate()

        let (model, content) = await readOffline(
            container: container, clock: clock, seconds: 30, scrollSaveDelay: .zero
        )
        content.heartbeatBarrier = { [hang] in await hang.wait() }
        let heartbeat = Task { @MainActor in await model.sendReadingIncrement() }
        await waitUntil(timeout: .seconds(5)) { content.heartbeatCalls.count == 1 }
        #expect(content.heartbeatCalls[0].deltaMs == 30_000)

        // 20 s more are genuinely read while that post is stuck.
        clock.advance(20)
        model.didScrollToBlock(2, blockCount: 10, chapterId: "ch-ah-1")

        // Teardown claims synchronously: the 20 s bank leaves with the hand-off
        // even though a post is in flight, and the in-flight interval is left
        // with its sender.
        model.onDisappear()
        // The hand-off is serialized behind the hanging post — one owner, one
        // queue — so release the post and let both finish.
        hang.open()
        await heartbeat.value
        await model.session.settle()
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 2 }

        let payloads = try readingRows(container).map {
            try $0.decodePayload(as: ReadingSessionPayload.self)
        }
        // Exactly the 50 s that were read — no more, no less, and once.
        let banked = payloads.compactMap(\.deltaMs)
        #expect(banked.count == 2)
        #expect(banked.reduce(0, +) == 50_000)
        #expect(Set(banked) == Set([30_000, 20_000]))
        for payload in payloads {
            #expect(payload.bookId == "atomic-habits")
            #expect(payload.chapterId == "ch-ah-1")
        }
        // Each interval keeps the instant it ENDED, so a drain after midnight
        // still lands on the day it was read (`…/reading-sessions/route.ts:56-60`).
        let occurredAt = payloads.compactMap(\.occurredAt).sorted()
        #expect(occurredAt.count == 2)
        let firstEnded = try #require(occurredAt.first)
        let lastEnded = try #require(occurredAt.last)
        #expect(abs(firstEnded.timeIntervalSince(start.addingTimeInterval(30))) < 0.001)
        #expect(abs(lastEnded.timeIntervalSince(start.addingTimeInterval(50))) < 0.001)
        // Nothing is still sitting in a bank nobody can reach.
        #expect(model.unconfirmedReadingMs == 0)

        // And the outbox transmits that total exactly once.
        let client = RecordingClient()
        let engine = SyncEngine(apiClient: client, container: container)
        await engine.drainAndWait(userId: "account-a")
        let bodies = await client.bodies
        let deltas = try bodies.map { body -> Int in
            let wire = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            return wire?["deltaMs"] as? Int ?? 0
        }
        #expect(deltas.count == 2)
        #expect(deltas.reduce(0, +) == 50_000)
        #expect(try readingRows(container).isEmpty)
    }

    // MARK: - The app leaving the foreground

    // `.onDisappear` is NOT called when iOS backgrounds, suspends, or kills the
    // app, so teardown alone left the app-kill half of the durability claim
    // unimplemented. `ReaderView` observes `scenePhase` and calls
    // `onEnterBackground()`; these tests drive that entry point.

    @Test("backgrounding the app persists the sitting without any teardown")
    func backgroundingBanksWithoutTeardown() async throws {
        let container = try makeContainer()
        let clock = Clock()
        let start = clock.now

        let (model, _) = await readOffline(container: container, clock: clock, seconds: 45)
        // The view is still on screen — nothing has been popped.
        model.onEnterBackground()
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 1 }

        let row = try #require(try readingRows(container).first)
        let payload = try row.decodePayload(as: ReadingSessionPayload.self)
        #expect(payload.deltaMs == 45_000)
        #expect(payload.bookId == "atomic-habits")
        #expect(payload.chapterId == "ch-ah-1")
        let occurredAt = try #require(payload.occurredAt)
        #expect(abs(occurredAt.timeIntervalSince(start.addingTimeInterval(45))) < 0.001)
        // Handed over, so the model no longer claims to hold it.
        #expect(model.unconfirmedReadingMs == 0)
    }

    @Test("a teardown after a background bank does not credit the same time twice")
    func teardownAfterBackgroundDoesNotDoubleCount() async throws {
        let container = try makeContainer()
        let clock = Clock()

        let (model, content) = await readOffline(container: container, clock: clock, seconds: 45)
        model.onEnterBackground()
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 1 }

        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !content.endSessionCalls.isEmpty }

        // One interval, one row: the route is an unconditional ADD
        // (`book-metrics-repo.ts:111`), so a second row would be invented time.
        try await Task.sleep(for: .milliseconds(200))
        #expect(try readingRows(container).count == 1)
        let payloads = try readingRows(container).map {
            try $0.decodePayload(as: ReadingSessionPayload.self)
        }
        #expect(payloads.map(\.deltaMs) == [45_000])
    }

    @Test("time spent outside the app is not credited, and returning resumes measuring")
    func backgroundGapIsNotCreditedAndForegroundResumes() async throws {
        let container = try makeContainer()
        let clock = Clock()

        let (model, _) = await readOffline(container: container, clock: clock, seconds: 45)
        model.onEnterBackground()
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 1 }

        // 60 s away — short enough that an unparked accrual would have banked
        // every millisecond of it as reading.
        clock.advance(60)
        model.onEnterForeground()
        clock.advance(20)
        model.didScrollToBlock(2, blockCount: 10, chapterId: "ch-ah-1")

        #expect(model.unconfirmedReadingMs == 20_000)
        #expect(try readingRows(container).count == 1)
    }

    @Test("re-offering the same interval does not queue a second increment")
    func enqueueIsIdempotentPerInterval() async throws {
        let container = try makeContainer()
        let suite = "DurableReadingTimeTests.idempotent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let live = LiveReaderRepository(
            client: MockAPIClient(),
            store: KeyValueStore(defaults: defaults),
            container: container,
            reachability: ReachabilityService(),
            accountID: "account-a"
        )
        let post = ReadingSessionAccrual.PendingPost(
            token: 7, deltaMs: 30_000, occurredAt: Date(timeIntervalSince1970: 1_700_000_045)
        )
        for _ in 0..<3 {
            let durable = await live.enqueueUnpostedReadingSession(
                bookId: "atomic-habits", chapterId: "ch-ah-1", sessionId: "s-1", post: post
            )
            #expect(durable)
        }
        #expect(try readingRows(container).count == 1)
    }

    @Test("time that could not be persisted stays banked instead of vanishing")
    func nonDurableEnqueueKeepsTheTimeBanked() async throws {
        let suite = "DurableReadingTimeTests.refused.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let content = FakeReaderRepository()
        content.acceptsIncrements = false
        content.acceptsOutboxEnqueue = false
        let clock = Clock()
        let model = ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: content,
            preferences: AppPreferences(defaults: defaults)
        )
        model.readingClock = { clock.now }
        model.load()
        await waitUntil(timeout: .seconds(5)) { !content.startSessionCalls.isEmpty }

        model.didScrollToBlock(0, blockCount: 10, chapterId: "ch-ah-1")
        clock.advance(20)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !content.outboxEnqueues.isEmpty }
        // The hand-off owns the interval until it reports back; awaiting the
        // session is what makes "returned to the bank" observable without a sleep.
        await model.session.settle()

        // Refused by both the server and the outbox: still measured, still
        // unconfirmed, never reported as recorded.
        #expect(model.unconfirmedReadingMs == 20_000)
    }
}
