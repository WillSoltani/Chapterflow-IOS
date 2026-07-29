import Testing
import Foundation
@testable import ReaderFeature
import Models
import Persistence

// MARK: - Reading-time lifecycle tests

@MainActor
struct ReadingSessionTests {

    // MARK: - Helpers

    private func makeModel(
        bookId: String = "test-book",
        chapterNumber: Int = 1,
        repo: FakeReaderRepository = FakeReaderRepository()
    ) -> ReaderModel {
        let prefs = AppPreferences(defaults: UserDefaults(suiteName: "test.session.\(UUID().uuidString)"))
        return ReaderModel(
            bookId: bookId,
            chapterNumber: chapterNumber,
            variantFamily: .emh,
            repository: repo,
            preferences: prefs
        )
    }

    // MARK: - Accrual start

    @Test("the reader starts accruing reading time after a successful load")
    func accrualStartsAfterLoad() async {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }

        #expect(model.session.isAccruing)
    }

    @Test("reading time is reported for the book that was actually read")
    func readingTimeCarriesTheBookIdentity() async {
        let fake = FakeReaderRepository()
        let clock = TestClock()
        let model = makeModel(bookId: "book-being-read", repo: fake)
        model.readingClock = clock.read
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }

        clock.advance(6)
        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !fake.readingTimeReports.isEmpty }

        #expect(fake.readingTimeReports.map(\.bookId) == ["book-being-read"])
        #expect(fake.totalReportedMs == 6_000)
    }

    @Test("no reading time accrues when the chapter fails to load")
    func accrualDoesNotStartOnError() async {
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

        #expect(!model.session.isAccruing)
        #expect(fake.readingTimeReports.isEmpty)
    }

    // MARK: - Accrual end

    @Test("onDisappear reports the reader's accrued time")
    func readingTimeReportedOnDisappear() async {
        let fake = FakeReaderRepository()
        let clock = TestClock()
        let model = makeModel(repo: fake)
        model.readingClock = clock.read
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }
        clock.advance(2)

        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !fake.readingTimeReports.isEmpty }

        #expect(fake.readingTimeReports.first?.bookId == "test-book")
        #expect(fake.readingTimeReports.first?.deltaMs == 2_000)
    }

    @Test("nothing is reported when the reader never loaded")
    func nothingReportedWithoutLoad() async {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)

        // No accrual window was ever opened, so there is no time to report and no
        // chapter identity to attach to one.
        model.onDisappear()
        await Task.yield()

        #expect(fake.readingTimeReports.isEmpty)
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
