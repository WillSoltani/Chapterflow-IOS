import CoreKit
import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import ReaderFeature

// WP-CONTRACT-03 — end-to-end reading-time accounting through ReaderModel.
//
// The deployed `POST /book/me/reading-sessions` records an additive `deltaMs`
// (app/app/api/book/me/reading-sessions/route.ts:52), so these tests assert on
// the number the reader actually reports: it must equal observed reading, must
// survive a rejected post without being lost, and must never be counted twice.

@MainActor
struct ReadingTimeAccountingTests {

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    /// Holds a repository call suspended so a test can interleave another
    /// caller against a request that is genuinely in flight.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false

        var isOpen: Bool {
            lock.lock()
            defer { lock.unlock() }
            return opened
        }

        func open() {
            lock.lock()
            opened = true
            lock.unlock()
        }

        func wait() async {
            let deadline = ContinuousClock().now + .seconds(10)
            while !isOpen, ContinuousClock().now < deadline {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    private func makeLoadedModel(
        repo: FakeReaderRepository,
        clock: Clock
    ) async -> ReaderModel {
        let prefs = AppPreferences(
            defaults: UserDefaults(suiteName: "test.accounting.\(UUID().uuidString)")
        )
        let model = ReaderModel(
            bookId: "test-book",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repo,
            preferences: prefs
        )
        model.readingClock = { clock.now }
        model.load()
        await waitUntil(timeout: .seconds(5)) { !repo.startSessionCalls.isEmpty }
        return model
    }

    private func chapterId(of model: ReaderModel) -> String {
        guard case .loaded(let controls) = model.phase else { return "" }
        return controls.resolvedChapter.chapterId
    }

    // MARK: - Session identity

    @Test("the live session identity is minted client-side, not awaited from the server")
    func sessionIdentityIsClientSide() async {
        // The deployed route answers { readingDay, trackedMinutesToday } and
        // never issues a sessionId (reading-sessions/route.ts:135). Waiting on
        // the server for one left sessionId permanently nil, so the live
        // repository must mint it locally — and must do so without transport.
        let suite = "ReadingTimeAccountingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let repository = LiveReaderRepository(
            client: MockAPIClient(),
            store: KeyValueStore(defaults: defaults),
            reachability: ReachabilityService(),
            accountID: "account-a"
        )

        let first = await repository.startReadingSession(bookId: "b", chapterId: "c")
        let second = await repository.startReadingSession(bookId: "b", chapterId: "c")
        #expect(first?.isEmpty == false)
        #expect(second?.isEmpty == false)
        #expect(first != second)
    }

    // MARK: - Measurement

    @Test("a heartbeat posts exactly the observed reading time")
    func heartbeatPostsObservedTime() async {
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)
        let chapter = chapterId(of: model)

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: chapter)
        await model.sendReadingIncrement()

        #expect(repo.heartbeatCalls.count == 1)
        #expect(repo.heartbeatCalls.first?.deltaMs == 30_000)
        // Accepted, so nothing is left unrecorded.
        #expect(model.unconfirmedReadingMs == 0)
    }

    @Test("time read while the reader is idle beyond the threshold is not counted")
    func idleTimeIsNotCounted() async {
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)
        let chapter = chapterId(of: model)

        // Well past the inactivity threshold with no scroll activity at all.
        // Reading is not scrolling, so accrual continues for the grace window and
        // then STOPS: the reader is billed 60 s, not the 90 s the clock advanced,
        // and never the rest of an afternoon with the app open on a table
        // (``ReadingSessionController/inactivityThreshold``).
        let grace = Int(ReadingSessionController.inactivityThreshold * 1_000)
        clock.advance(ReaderModel.inactivityThreshold + 30)
        await model.sendReadingIncrement()

        #expect(repo.heartbeatCalls.map(\.deltaMs) == [grace])
        #expect(model.unconfirmedReadingMs == 0)

        // Still idle: the watermark does not move again.
        clock.advance(120)
        await model.sendReadingIncrement()
        #expect(repo.heartbeatCalls.count == 1)

        // Reading resumes: the idle stretch is skipped, not back-filled.
        clock.advance(20)
        model.didScrollToBlock(1, blockCount: 10, chapterId: chapter)
        clock.advance(25)
        model.didScrollToBlock(2, blockCount: 10, chapterId: chapter)
        await model.sendReadingIncrement()

        #expect(repo.heartbeatCalls.count == 2)
        #expect(repo.heartbeatCalls[1].deltaMs == 25_000)
    }

    @Test("a long gap with no activity contributes only the grace window, never the gap")
    func backgroundGapContributesNothing() async {
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)
        let chapter = chapterId(of: model)

        clock.advance(10)
        model.didScrollToBlock(1, blockCount: 10, chapterId: chapter)

        // The app is suspended for an hour; the heartbeat tick lands late. The
        // 10 s genuinely read is flushed, and the suspended hour contributes at
        // most the inactivity grace window — 70 s billed for 3 610 s of clock.
        //
        // The grace is not billed at all on the path that actually knows the app
        // left the foreground: `onEnterBackground` parks the clock at that
        // instant. See ReaderDurabilityTests
        // "backgrounding banks the reading time, and the time spent away is never
        // billed", which pins 5 s + 4 s across a 600 s absence.
        let grace = Int(ReadingSessionController.inactivityThreshold * 1_000)
        clock.advance(3_600)
        await model.sendReadingIncrement()
        #expect(repo.heartbeatCalls.count == 1)
        #expect(repo.heartbeatCalls[0].deltaMs == 10_000 + grace)
        #expect(model.unconfirmedReadingMs == 0)

        // Back in the foreground: only newly observed reading is counted.
        clock.advance(15)
        model.didScrollToBlock(2, blockCount: 10, chapterId: chapter)
        clock.advance(20)
        await model.sendReadingIncrement()
        #expect(repo.heartbeatCalls.count == 2)
        #expect(repo.heartbeatCalls[1].deltaMs == 20_000)
    }

    // MARK: - Retry safety

    @Test("a rejected post keeps its time and retries the SAME interval, never twice")
    func rejectedPostRetriesSameInterval() async {
        let clock = Clock()
        let repo = FakeReaderRepository()
        repo.acceptsIncrements = false
        let model = await makeLoadedModel(repo: repo, clock: clock)
        let chapter = chapterId(of: model)

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: chapter)
        await model.sendReadingIncrement()

        #expect(repo.heartbeatCalls.count == 1)
        #expect(repo.heartbeatCalls[0].deltaMs == 30_000)
        // Not accepted → still unrecorded, so it must not be released.
        #expect(model.unconfirmedReadingMs == 30_000)

        // More reading, then a retry: the SAME 30 s interval is re-offered.
        clock.advance(30)
        model.didScrollToBlock(2, blockCount: 10, chapterId: chapter)
        await model.sendReadingIncrement()
        #expect(repo.heartbeatCalls.count == 2)
        #expect(repo.heartbeatCalls[1].deltaMs == 30_000)
        #expect(model.unconfirmedReadingMs == 60_000)

        // The server accepts this time; only the retried interval is released.
        repo.acceptsIncrements = true
        await model.sendReadingIncrement()
        #expect(repo.heartbeatCalls[2].deltaMs == 30_000)
        #expect(model.unconfirmedReadingMs == 30_000)

        // The remaining measured time posts next, and the session totals exactly
        // the 60 s that were read — not the 90 s of posted attempts.
        await model.sendReadingIncrement()
        #expect(repo.heartbeatCalls[3].deltaMs == 30_000)
        #expect(model.unconfirmedReadingMs == 0)
    }

    @Test("backing out mid-flight never transmits the same interval twice")
    func teardownDoesNotResendAnInFlightPost() async {
        // The deployed route has NO dedupe: book-metrics-repo.ts:111 does an
        // unconditional `ADD totalActiveMs :delta` and no route reads an
        // Idempotency-Key header. Two senders transmitting one interval
        // therefore inflate the minutes the product reports. Here the heartbeat
        // POST is slow and the user taps back out while it is still in flight.
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)
        let chapter = chapterId(of: model)

        clock.advance(30)
        model.didScrollToBlock(1, blockCount: 10, chapterId: chapter)

        let gate = Gate()
        repo.heartbeatBarrier = { [gate] in await gate.wait() }
        let heartbeat = Task { @MainActor in
            await model.sendReadingIncrement()
        }
        await waitUntil(timeout: .seconds(5)) { repo.heartbeatCalls.count == 1 }

        // Back out while the 30 s post is on the wire. Teardown claims
        // synchronously and deliberately does NOT claim the interval the
        // heartbeat is still transmitting.
        model.onDisappear()
        gate.open()
        await heartbeat.value
        await model.session.settle()

        // Teardown sent NOTHING of its own: the heartbeat owned that interval.
        #expect(repo.endSessionCalls.count == 1)
        #expect(repo.endSessionCalls.first?.deltaMs == nil)

        // Exactly one transmission of exactly the 30 s that were read.
        #expect(repo.heartbeatCalls.count == 1)
        #expect(repo.heartbeatCalls[0].deltaMs == 30_000)
        let transmitted = repo.heartbeatCalls.reduce(0) { $0 + $1.deltaMs }
            + repo.endSessionCalls.compactMap(\.deltaMs).reduce(0, +)
        #expect(transmitted == 30_000)
        #expect(model.unconfirmedReadingMs == 0)
    }

    @Test("every posted increment is inside the range the deployed validator accepts")
    func everyPostIsWithinDeployedRange() async {
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)
        let chapter = chapterId(of: model)

        for index in 1...40 {
            clock.advance(45)
            model.didScrollToBlock(index % 10, blockCount: 10, chapterId: chapter)
            await model.sendReadingIncrement()
        }
        #expect(!repo.heartbeatCalls.isEmpty)
        for call in repo.heartbeatCalls {
            #expect(call.deltaMs >= ReadingSessionContract.minDeltaMs)
            #expect(call.deltaMs <= ReadingSessionContract.maxDeltaMs)
        }
    }

    // MARK: - Teardown

    @Test("onDisappear posts the remaining measured time exactly once")
    func disappearPostsRemainder() async {
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)
        let chapter = chapterId(of: model)

        clock.advance(12)
        model.didScrollToBlock(1, blockCount: 10, chapterId: chapter)
        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !repo.endSessionCalls.isEmpty }

        #expect(repo.endSessionCalls.count == 1)
        #expect(repo.endSessionCalls.first?.deltaMs == 12_000)
        await waitUntil(timeout: .seconds(5)) { model.unconfirmedReadingMs == 0 }
        #expect(model.unconfirmedReadingMs == 0)
    }

    @Test("onDisappear with nothing measured still tears down but posts no increment")
    func disappearWithoutMeasuredTime() async {
        let clock = Clock()
        let repo = FakeReaderRepository()
        let model = await makeLoadedModel(repo: repo, clock: clock)

        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !repo.endSessionCalls.isEmpty }

        // The lifecycle call still happens (teardown stays observable) but the
        // deployed route rejects a zero increment, so nothing is invented.
        #expect(repo.endSessionCalls.count == 1)
        #expect(repo.endSessionCalls.first?.deltaMs == nil)
    }
}
