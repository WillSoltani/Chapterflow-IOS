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

    // MARK: - Harness

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = Date(timeIntervalSince1970: 1_700_000_000)

        var now: Date {
            lock.lock()
            defer { lock.unlock() }
            return instant
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock()
            instant = instant.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    /// One-shot gate. `wait()` suspends until `open()` is called — no polling
    /// and no wall-clock sleep, so a test orders the hand-off against a
    /// deallocation exactly rather than approximately.
    private final class OneShotGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func open() {
            lock.lock()
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending { waiter.resume() }
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }
    }

    /// Records every request body the drain transmits.
    private actor RecordingClient: APIClientProtocol {
        private(set) var bodies: [Data] = []

        func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
            if let body = endpoint.httpBody { bodies.append(body) }
            return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
        }
    }

    /// Content and session I/O are faked; the DURABILITY path is production
    /// code — `enqueueUnpostedReadingSession` is forwarded to the real
    /// ``LiveReaderRepository`` writing into a real SwiftData container.
    private struct OutboxBackedRepository: ReaderRepository {
        let content: FakeReaderRepository
        let live: LiveReaderRepository
        /// Awaited inside `endReadingSession` before it answers, so a test can
        /// hold the durable hand-off suspended and release the reader model out
        /// from under it.
        var beforeEndSession: (@Sendable () async -> Void)?

        func getChapter(bookId: String, n: Int, mode: String?) async throws -> ChapterResponse {
            try await content.getChapter(bookId: bookId, n: n, mode: mode)
        }

        func patchBookCursor(bookId: String, chapterId: String) async throws {
            try await content.patchBookCursor(bookId: bookId, chapterId: chapterId)
        }

        func startReadingSession(bookId: String, chapterId: String) async -> String? {
            await content.startReadingSession(bookId: bookId, chapterId: chapterId)
        }

        func postReadingHeartbeat(
            bookId: String,
            chapterId: String,
            sessionId: String?,
            post: ReadingSessionAccrual.PendingPost
        ) async -> Bool {
            await content.postReadingHeartbeat(
                bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
            )
        }

        func endReadingSession(
            bookId: String,
            chapterId: String,
            sessionId: String?,
            post: ReadingSessionAccrual.PendingPost?
        ) async -> Bool {
            if let beforeEndSession { await beforeEndSession() }
            return await content.endReadingSession(
                bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
            )
        }

        func enqueueUnpostedReadingSession(
            bookId: String,
            chapterId: String,
            sessionId: String?,
            post: ReadingSessionAccrual.PendingPost
        ) async -> Bool {
            await live.enqueueUnpostedReadingSession(
                bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
            )
        }

        func getBookState(bookId: String) async throws -> BookStateResponse {
            try await content.getBookState(bookId: bookId)
        }

        func saveScrollPosition(bookId: String, chapterNumber: Int, blockIndex: Int) {
            content.saveScrollPosition(
                bookId: bookId, chapterNumber: chapterNumber, blockIndex: blockIndex
            )
        }

        func loadScrollPosition(bookId: String, chapterNumber: Int) -> Int? {
            content.loadScrollPosition(bookId: bookId, chapterNumber: chapterNumber)
        }

        func getBookManifest(bookId: String) async throws -> BookManifest {
            try await content.getBookManifest(bookId: bookId)
        }
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV7.models)
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    private func readingRows(_ container: ModelContainer) throws -> [PendingMutation] {
        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        return rows.filter { $0.kind == .readingSession }
    }

    /// Loads a reader whose session posts always fail (offline), banks
    /// `seconds` of observed reading, and tears the model down.
    private func readOfflineThenTearDown(
        container: ModelContainer,
        clock: Clock,
        seconds: TimeInterval
    ) async -> FakeReaderRepository {
        let (model, content) = await readOffline(
            container: container, clock: clock, seconds: seconds
        )
        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !content.endSessionCalls.isEmpty }
        return content
    }

    /// Loads a reader whose session posts always fail (offline) and banks
    /// `seconds` of observed reading, WITHOUT tearing the model down.
    private func readOffline(
        container: ModelContainer,
        clock: Clock,
        seconds: TimeInterval,
        scrollSaveDelay: Duration = .milliseconds(500),
        beforeEndSession: (@Sendable () async -> Void)? = nil
    ) async -> (model: ReaderModel, content: FakeReaderRepository) {
        let suite = "DurableReadingTimeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let content = FakeReaderRepository()
        content.acceptsIncrements = false          // offline / server refused
        let repository = OutboxBackedRepository(
            content: content,
            live: LiveReaderRepository(
                client: MockAPIClient(),
                store: KeyValueStore(defaults: defaults),
                container: container,
                reachability: ReachabilityService(),
                accountID: "account-a"
            ),
            beforeEndSession: beforeEndSession
        )
        let model = ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repository,
            preferences: AppPreferences(defaults: defaults)
        )
        model.readingClock = { clock.now }
        model.scrollSaveDelay = scrollSaveDelay
        model.load()
        await waitUntil(timeout: .seconds(5)) { !content.startSessionCalls.isEmpty }

        model.didScrollToBlock(0, blockCount: 10, chapterId: "ch-ah-1")
        clock.advance(seconds)
        model.didScrollToBlock(1, blockCount: 10, chapterId: "ch-ah-1")
        return (model, content)
    }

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
        let handOff = try #require(loaded?.model.readingTimeHandOffTask)

        // Drop that only reference. This test and the hand-off are both on the
        // main actor and the main actor has not been yielded since
        // `onDisappear()`, so the hand-off task has NOT executed a single line
        // yet — the reader is gone before it starts.
        loaded = nil
        #expect(deallocated == nil, "the model must be releasable the moment the reader is popped")

        // Now let it run to completion. No wall-clock sleep decides the ordering.
        release.open()
        await handOff.value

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
        let heartbeat = Task { @MainActor in
            await model.sendReadingIncrement(
                bookId: "atomic-habits", chapterId: "ch-ah-1", repo: model.repository
            )
        }
        await waitUntil(timeout: .seconds(5)) { content.heartbeatCalls.count == 1 }
        #expect(content.heartbeatCalls[0].deltaMs == 30_000)

        // 20 s more are genuinely read while that post is stuck.
        clock.advance(20)
        model.didScrollToBlock(2, blockCount: 10, chapterId: "ch-ah-1")

        model.onDisappear()
        await model.readingTimeHandOffTask?.value
        // The bank left with the hand-off even though a post was in flight.
        await waitUntil(timeout: .seconds(5)) { (try? readingRows(container).count) == 1 }

        // Now the hanging post fails.
        hang.open()
        await heartbeat.value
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
        // The hand-off owns the interval until it reports back; awaiting it is
        // what makes "returned to the bank" observable without a sleep.
        await model.readingTimeHandOffTask?.value

        // Refused by both the server and the outbox: still measured, still
        // unconfirmed, never reported as recorded.
        #expect(model.unconfirmedReadingMs == 20_000)
    }
}
