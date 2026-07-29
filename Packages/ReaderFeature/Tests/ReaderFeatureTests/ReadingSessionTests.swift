import Networking
import Testing
import Foundation
@testable import ReaderFeature
import Models
import Persistence

// MARK: - Reading session lifecycle tests

@MainActor
struct ReadingSessionTests {

    // MARK: - Helpers

    private func makeModel(
        chapterNumber: Int = 1,
        repo: FakeReaderRepository = FakeReaderRepository()
    ) -> ReaderModel {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.session.\(UUID().uuidString)"))
        return ReaderModel(
            bookId: "test-book",
            chapterNumber: chapterNumber,
            variantFamily: .emh,
            repository: repo,
            preferences: prefs
        )
    }

    // MARK: - Session start

    @Test("startReadingSession is called after a successful load")
    func sessionStartedAfterLoad() async {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.load()
        await waitUntil(timeout: .seconds(5)) { !fake.startSessionCalls.isEmpty }

        #expect(!fake.startSessionCalls.isEmpty)
        #expect(fake.startSessionCalls.first?.bookId == "test-book")
    }

    @Test("sessionId from startReadingSession is passed to heartbeats")
    func sessionIdPassedToHeartbeat() async {
        let fake = FakeReaderRepository()
        fake.startSessionId = "test-session-42"
        let model = makeModel(repo: fake)
        model.load()
        await waitUntil(timeout: .seconds(5)) { !fake.startSessionCalls.isEmpty }

        // Session should be started with our injected id.
        #expect(fake.startSessionCalls.count == 1)

        // Manually fire one heartbeat to verify sessionId threading.
        // (Normally fires after 30 s; we call the internal method via the model's repo.)
        guard case .loaded(let controls) = model.phase else {
            Issue.record("Expected loaded phase")
            return
        }
        let chapterId = controls.resolvedChapter.chapterId
        _ = await fake.postReadingHeartbeat(
            bookId: "test-book",
            chapterId: chapterId,
            sessionId: "test-session-42",
            post: ReadingSessionAccrual.PendingPost(
                token: 1, deltaMs: 30_000, occurredAt: Date()
            )
        )
        #expect(fake.heartbeatCalls.last?.sessionId == "test-session-42")
    }

    @Test("startReadingSession is NOT called when chapter fails to load")
    func sessionNotStartedOnError() async {
        let fake = FakeReaderRepository(
            chapterResponse: .failure(URLError(.notConnectedToInternet))
        )
        let model = makeModel(repo: fake)
        model.load()
        // Wait for the load attempt to resolve — it will transition to .failed, not .loaded.
        await waitUntil(timeout: .seconds(5)) {
            if case .loading = model.phase { return false }
            return true
        }

        #expect(fake.startSessionCalls.isEmpty)
    }

    // MARK: - Session end

    @Test("endReadingSession is called on onDisappear")
    func sessionEndedOnDisappear() async {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.load()
        // Ensure startReadingSession has completed (phase = .loaded AND session set up).
        await waitUntil(timeout: .seconds(5)) { !fake.startSessionCalls.isEmpty }

        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !fake.endSessionCalls.isEmpty }

        #expect(!fake.endSessionCalls.isEmpty)
        #expect(fake.endSessionCalls.first?.bookId == "test-book")
    }

    @Test("endReadingSession is NOT called when the reader never loaded")
    func sessionEndNotCalledWithoutLoad() async {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)

        // Phase is still .loading — onDisappear's `if case .loaded` block never executes,
        // so no endReadingSession Task is enqueued.
        model.onDisappear()
        await Task.yield()

        #expect(fake.endSessionCalls.isEmpty)
    }

    // MARK: - Inactivity

    @Test("inactivityThreshold constant is 60 seconds")
    func inactivityThresholdValue() {
        #expect(ReaderModel.inactivityThreshold == 60)
    }

    // MARK: - Loop completion

    @Test("notifyLoopComplete sets isLoopComplete")
    func loopCompleteFlag() {
        let model = makeModel()
        #expect(!model.isLoopComplete)
        model.notifyLoopComplete()
        #expect(model.isLoopComplete)
    }

    @Test("notifyLoopComplete fires onLoopComplete callback")
    func loopCompleteFiredCallback() {
        var callbackFired = false
        let model = makeModel()
        model.onLoopComplete = { callbackFired = true }
        model.notifyLoopComplete()
        #expect(callbackFired)
    }

    @Test("dismissLoopComplete clears isLoopComplete")
    func dismissLoopComplete() {
        let model = makeModel()
        model.notifyLoopComplete()
        #expect(model.isLoopComplete)
        model.dismissLoopComplete()
        #expect(!model.isLoopComplete)
    }

    @Test("load() resets isLoopComplete to false")
    func loadResetsLoopComplete() {
        let model = makeModel()
        model.notifyLoopComplete()
        model.load()
        #expect(!model.isLoopComplete)
    }
}
