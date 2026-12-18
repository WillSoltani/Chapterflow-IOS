import CoreKit
import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import ReaderFeature

// CL-018 — on background, the hand-off POSTed reading time first
// (`ReadingTimeHandOff.endSessionAndPersist`: `await repository.endReadingSession`)
// and persisted only afterwards, with no background-task assertion. iOS suspends
// a backgrounded app shortly after, and may kill it with no further callback, so a
// kill while that POST was on the wire lost the whole sitting.
//
// These drive the production exit path, `ReaderModel.onEnterBackground()`, against
// a `FakeReaderRepository` that records every reading-time call in order
// (`sessionEventLog`) and can hold a POST on the wire indefinitely
// (`heartbeatBarrier`).

/// A background-task seam that records what the reader asked of it.
@MainActor
private final class RecordingBackgroundTask: ReadingBackgroundTask {
    private let repo: FakeReaderRepository
    private(set) var begins: [String] = []
    private(set) var ends: [Int] = []
    /// How many intervals were already durable when the assertion was begun.
    private(set) var durableAtBegin: Int?
    private(set) var expiry: (@MainActor @Sendable () -> Void)?
    private var next = 41

    init(repo: FakeReaderRepository) {
        self.repo = repo
    }

    func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> ReadingBackgroundAssertion? {
        begins.append(name)
        durableAtBegin = repo.stagedReadingSessions.count + repo.outboxEnqueues.count
        expiry = onExpiry
        next += 1
        return ReadingBackgroundAssertion(rawValue: next)
    }

    func endAssertion(_ assertion: ReadingBackgroundAssertion) {
        ends.append(assertion.rawValue)
    }
}

@MainActor
@Suite("Background reading-time durability (CL-018)", .serialized)
struct BackgroundReadingTimeDurabilityTests {

    private func makeLoadedModel(
        repo: FakeReaderRepository,
        clock: TestClock,
        backgroundTask: (any ReadingBackgroundTask)? = nil
    ) async -> ReaderModel {
        let model = ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repo,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "bg-durability.\(UUID().uuidString)")),
            isConnected: { true }
        )
        model.readingClock = clock.read
        // No periodic tick: every report below is caused by the lifecycle.
        model.readingTimeReportInterval = .seconds(3_600)
        if let backgroundTask { model.readingBackgroundTask = backgroundTask }
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }
        return model
    }

    /// Reads for `seconds` with activity every 50 s, inside the inactivity
    /// window, so all of it is creditable.
    private func read(_ model: ReaderModel, clock: TestClock, seconds: Int) {
        var elapsed = 0
        var block = 0
        while elapsed < seconds {
            let step = min(50, seconds - elapsed)
            clock.advance(TimeInterval(step))
            elapsed += step
            block = (block + 1) % 10
            model.didScrollToBlock(block, blockCount: 10, chapterId: "ch-ah-1")
        }
    }

    // MARK: - R

    @Test("backgrounding persists every claimed interval before any POST starts", .timeLimit(.minutes(1)))
    func backgroundPersistsEveryClaimedIntervalBeforeAnyPost() async {
        let repo = FakeReaderRepository()
        let wire = AsyncGate()
        // The POST goes on the wire and never comes back — the process is killed.
        repo.heartbeatBarrier = { await wire.wait() }
        let clock = TestClock()
        let model = await makeLoadedModel(repo: repo, clock: clock)

        // Past the deployed 1 h per-post ceiling, so the sitting is two intervals.
        read(model, clock: clock, seconds: 3_700)
        model.onEnterBackground()
        await waitUntil(timeout: .seconds(5)) { wire.hasWaiter }

        // While the POST is suspended, EVERY interval is already in the outbox.
        #expect(repo.stagedReadingSessions.map(\.deltaMs) == [3_600_000, 100_000])
        #expect(repo.stagedReadingSessions.allSatisfy { $0.chapterId == "ch-ah-1" })
        let log = repo.sessionEventLog
        let firstNetwork = log.firstIndex { $0.hasPrefix("end:") || $0.hasPrefix("heartbeat:") }
        let lastDurable = log.lastIndex { $0.hasPrefix("stage:") || $0.hasPrefix("outbox:") }
        #expect(firstNetwork != nil && lastDurable != nil)
        if let firstNetwork, let lastDurable {
            #expect(lastDurable < firstNetwork, "a request started before every interval was durable: \(log)")
        }
        // One interval is on the wire, under its row; the other is the outbox's.
        #expect(repo.readingTimeReports.map(\.deltaMs) == [3_600_000])
        #expect(model.unconfirmedReadingMs == 0)

        wire.open()
        await model.session.settle()
        // Accepted: that row is retired, so the drain never sends it again.
        #expect(repo.retiredReadingSessions.map(\.deltaMs) == [3_600_000])
    }

    @Test("a refused background post leaves its staged row as the only poster, never re-queued")
    func refusedBackgroundPostLeavesTheRowAlone() async {
        let repo = FakeReaderRepository()
        repo.acceptsIncrements = false
        let clock = TestClock()
        let model = await makeLoadedModel(repo: repo, clock: clock)

        read(model, clock: clock, seconds: 30)
        model.onEnterBackground()
        await model.session.settle()

        #expect(repo.stagedReadingSessions.map(\.deltaMs) == [30_000])
        #expect(repo.readingTimeReports.map(\.deltaMs) == [30_000])
        // Durable already: not retired, not written a second time, not re-banked.
        #expect(repo.retiredReadingSessions.isEmpty)
        #expect(repo.outboxEnqueues.isEmpty)
        #expect(model.unconfirmedReadingMs == 0)
    }

    // MARK: - S

    @Test("the assertion is begun before the durable write and ended exactly once, after the commit settles")
    func assertionBracketsTheBackgroundCommit() async {
        let repo = FakeReaderRepository()
        let clock = TestClock()
        let tasks = RecordingBackgroundTask(repo: repo)
        let model = await makeLoadedModel(repo: repo, clock: clock, backgroundTask: tasks)

        read(model, clock: clock, seconds: 30)
        model.onEnterBackground()

        // Begun on the call, before anything was written; not yet ended.
        #expect(tasks.begins == [ReadingBackgroundHold.assertionName])
        #expect(tasks.durableAtBegin == 0)
        #expect(tasks.ends.isEmpty, "the assertion ended before the commit it protects ran")

        await model.session.settle()
        #expect(repo.stagedReadingSessions.map(\.deltaMs) == [30_000])
        #expect(tasks.ends == [42], "the assertion was not ended exactly once after the commit settled")

        // A second background with nothing left to commit still balances.
        model.onEnterForeground()
        model.onEnterBackground()
        await model.session.settle()
        #expect(tasks.begins.count == 2)
        #expect(tasks.ends == [42, 43])

        // The foreground close takes no assertion.
        model.onDisappear()
        await model.session.settle()
        #expect(tasks.begins.count == 2)
    }

    @Test("the expiration handler ends the assertion, and the settle does not end it again", .timeLimit(.minutes(1)))
    func expiryEndsTheAssertionOnce() async {
        let repo = FakeReaderRepository()
        let wire = AsyncGate()
        repo.heartbeatBarrier = { await wire.wait() }
        let clock = TestClock()
        let tasks = RecordingBackgroundTask(repo: repo)
        let model = await makeLoadedModel(repo: repo, clock: clock, backgroundTask: tasks)

        read(model, clock: clock, seconds: 30)
        model.onEnterBackground()
        await waitUntil(timeout: .seconds(5)) { wire.hasWaiter }
        #expect(tasks.ends.isEmpty)
        // Durable before iOS took the time back.
        #expect(repo.stagedReadingSessions.map(\.deltaMs) == [30_000])

        tasks.expiry?()
        #expect(tasks.ends == [42], "iOS's expiry handler did not end the assertion")

        wire.open()
        await model.session.settle()
        #expect(tasks.ends == [42], "the assertion was ended twice")
    }

    @Test("signed out on background: the assertion still brackets the outbox write, and nothing is sent")
    func outOfScopeBackgroundIsAssertedAndNeverTransmitted() async {
        let repo = FakeReaderRepository()
        let clock = TestClock()
        let tasks = RecordingBackgroundTask(repo: repo)
        let permit = SessionWorkPermit()
        let model = ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repo,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "bg-durability.scope.\(UUID().uuidString)")),
            workPermit: permit,
            isConnected: { true }
        )
        model.readingClock = clock.read
        model.readingTimeReportInterval = .seconds(3_600)
        model.readingBackgroundTask = tasks
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }

        read(model, clock: clock, seconds: 20)
        permit.invalidate()
        model.onEnterBackground()
        #expect(tasks.begins.count == 1)
        await model.session.settle()

        #expect(repo.readingTimeReports.isEmpty)
        #expect(repo.outboxEnqueues.map(\.deltaMs) == [20_000])
        #expect(tasks.ends == [42])
    }
}
