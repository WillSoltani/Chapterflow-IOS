import Testing
import Foundation
import CoreKit
import Models
import Persistence
import Networking
import SwiftData
@testable import ReaderFeature

// MARK: - Reader durability

/// WP-READER-02: the reader never loses a reader's place and never lies about progress.
///
/// Each test here reproduces a defect found in the reader at base `d8ca29c`:
/// a debounced position dropped on close, duplicate/orphaned reading sessions,
/// heartbeats that outlive the account session, and a cursor advance dropped on
/// a failed write.
@Suite("Reader durability")
@MainActor
struct ReaderDurabilityTests {

    // MARK: - Helpers

    private func makeModel(
        chapterNumber: Int = 1,
        repo: any ReaderRepository,
        permit: SessionWorkPermit = SessionWorkPermit()
    ) -> ReaderModel {
        let prefs = AppPreferences(
            defaults: UserDefaults(suiteName: "test.durability.\(UUID().uuidString)")
        )
        return ReaderModel(
            bookId: "test-book",
            chapterNumber: chapterNumber,
            variantFamily: .emh,
            repository: repo,
            preferences: prefs,
            workPermit: permit
        )
    }

    private func waitForLoaded(_ model: ReaderModel) async {
        await waitUntil(timeout: .seconds(5)) {
            if case .loaded = model.phase { return true }
            return false
        }
    }

    // MARK: - 1. Position durability

    @Test("reading position survives closing the reader inside the debounce window")
    func positionSurvivesImmediateClose() async throws {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.load()
        await waitForLoaded(model)

        // Production debounce is 500 ms. The reader scrolls and the screen closes
        // immediately after — a back tap, a Done tap, or a chapter change.
        model.didScrollToBlock(12, blockCount: 40, chapterId: "ch-ah-1")
        model.onDisappear()

        try await Task.sleep(for: .milliseconds(800))
        #expect(fake.loadScrollPosition(bookId: "test-book", chapterNumber: 1) == 12)
    }

    @Test("the reading position survives a force quit and restores on relaunch")
    func positionSurvivesForceQuit() async throws {
        let fake = FakeReaderRepository()
        var model: ReaderModel? = makeModel(repo: fake)
        model?.load()
        await waitForLoaded(try #require(model))

        // Production debounce (500 ms) — deliberately not shortened, so nothing
        // below can be explained by the timer having fired.
        model?.didScrollToBlock(2, blockCount: 40, chapterId: "ch-ah-1")

        // The reader swipes up and force-quits from the app switcher. The scene
        // reaches `.background`; `onDisappear` is never delivered, and the model
        // dies with the process while the debounce task is still asleep.
        model?.onEnterBackground()
        model = nil

        #expect(fake.loadScrollPosition(bookId: "test-book", chapterNumber: 1) == 2)

        // Relaunch: a brand-new model over the same durable store.
        let restored = makeModel(repo: fake)
        restored.load()
        await waitForLoaded(restored)
        guard case .loaded(let controls) = restored.phase else {
            Issue.record("Expected .loaded after relaunch")
            return
        }
        #expect(controls.pendingScrollAnchor == 2)
    }

    @Test("the chapter advance is sent when the app is backgrounded, not held until close")
    func cursorAdvanceIsSentOnBackground() async throws {
        let fake = FakeReaderRepository()
        var model: ReaderModel? = makeModel(chapterNumber: 2, repo: fake)
        model?.load()
        await waitForLoaded(try #require(model))

        // A quarter of the way in — well short of the chapter-end threshold that
        // pushes the cursor on its own. The reader then backgrounds the app and
        // never comes back: the process is killed from the app switcher.
        model?.didScrollToBlock(10, blockCount: 40, chapterId: "ch-ah-2")
        #expect(fake.patchCursorCalls.isEmpty)
        model?.onEnterBackground()
        try await Task.sleep(for: .milliseconds(300))
        model = nil

        #expect(fake.patchCursorCalls.count == 1)
        #expect(fake.patchCursorCalls.first?.bookId == "test-book")
    }

    @Test("re-loading the reader does not discard an unflushed position")
    func positionSurvivesReload() async throws {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.load()
        await waitForLoaded(model)

        model.didScrollToBlock(9, blockCount: 40, chapterId: "ch-ah-1")
        model.load()

        try await Task.sleep(for: .milliseconds(800))
        #expect(fake.loadScrollPosition(bookId: "test-book", chapterNumber: 1) == 9)
    }

    // MARK: - 2. Session lifecycle

    @Test("a repeated onDisappear reports the reader's time exactly once")
    func readingTimeReportedExactlyOnce() async throws {
        let fake = FakeReaderRepository()
        let clock = TestClock()
        let model = makeModel(repo: fake)
        model.readingClock = clock.read
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }
        clock.advance(5)

        // SwiftUI can deliver onDisappear more than once for one presentation.
        model.onDisappear()
        model.onDisappear()

        await waitUntil(timeout: .seconds(5)) { !fake.readingTimeReports.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.readingTimeReports.count == 1)
        #expect(fake.totalReportedMs == 5_000)
        #expect(fake.readingTimeReports.first?.bookId == "test-book")
    }

    @Test("re-loading the reader reports the previous window before the new one accrues")
    func reloadReportsPreviousWindowOnce() async throws {
        let fake = FakeReaderRepository()
        let clock = TestClock()
        let model = makeModel(repo: fake)
        model.readingClock = clock.read
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }
        clock.advance(4)

        // Rapid open/close/open: a retry or chapter re-entry re-runs load().
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            fake.readingTimeReports.count == 1 && model.session.isAccruing
        }
        clock.advance(3)
        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { fake.readingTimeReports.count == 2 }
        try await Task.sleep(for: .milliseconds(100))

        // Seven seconds were read. Seven are billed — not eleven, which is what a
        // window that re-reports what the previous one already sent would produce.
        #expect(fake.readingTimeReports.map(\.deltaMs) == [4_000, 3_000])
        #expect(fake.totalReportedMs == 7_000)
    }

    @Test("backgrounding banks the reading time, and the time spent away is never billed")
    func backgroundingBanksTimeAndDoesNotBillTimeAway() async throws {
        let fake = FakeReaderRepository()
        let clock = TestClock()
        let model = makeModel(repo: fake)
        model.readingClock = clock.read
        // No periodic tick: every report below is caused by a lifecycle event.
        model.readingTimeReportInterval = .seconds(600)
        model.load()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }

        // Five seconds of reading, then the app goes to the background.
        clock.advance(5)
        model.onEnterBackground()
        await waitUntil(timeout: .seconds(5)) { fake.readingTimeReports.count == 1 }
        #expect(fake.totalReportedMs == 5_000)

        // Ten minutes on the home screen. None of it is reading.
        clock.advance(600)
        model.onEnterForeground()
        await waitUntil(timeout: .seconds(5)) { model.session.isAccruing }
        clock.advance(4)
        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { fake.readingTimeReports.count == 2 }
        try await Task.sleep(for: .milliseconds(100))

        // Nine seconds were read. Nine are billed — not 609, and not 14, which is
        // what re-reporting the banked window on the way back would produce.
        #expect(fake.readingTimeReports.map(\.deltaMs) == [5_000, 4_000])
        #expect(fake.totalReportedMs == 9_000)
    }

    @Test("a reader that never loaded does not accrue reading time on foreground")
    func foregroundDoesNotAccrueWithoutALoadedChapter() async throws {
        let fake = FakeReaderRepository(chapterResponse: .failure(AppError.offline))
        let clock = TestClock()
        let model = makeModel(repo: fake)
        model.readingClock = clock.read
        model.readingTimeReportInterval = .milliseconds(10)
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .failed = model.phase { return true }
            return false
        }

        model.onEnterForeground()
        clock.advance(30)
        try await Task.sleep(for: .milliseconds(150))

        // An error screen is not a chapter: no minutes may be claimed for it.
        #expect(model.session.isAccruing == false)
        #expect(fake.readingTimeReports.isEmpty)
    }

    @Test("reading time stops being reported when the account session is invalidated (A → sign out → B)")
    func reportingStopsOnAccountInvalidation() async throws {
        let permit = SessionWorkPermit()
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake, permit: permit)
        model.readingTimeReportInterval = .milliseconds(10)
        model.load()
        await waitUntil(timeout: .seconds(5)) { fake.readingTimeReports.count >= 2 }

        // Account A signs out: the session scope is invalidated.
        permit.invalidate()
        let atSignOut = fake.readingTimeReports.count

        try await Task.sleep(for: .milliseconds(200))
        #expect(fake.readingTimeReports.count == atSignOut)
    }

    @Test("no reading-time timer outlives the reader that started it")
    func reportingStopsWhenTheReaderIsTornDown() async throws {
        let fake = FakeReaderRepository()
        var model: ReaderModel? = makeModel(repo: fake)
        model?.readingTimeReportInterval = .milliseconds(10)
        model?.load()
        await waitUntil(timeout: .seconds(5)) { fake.readingTimeReports.count >= 2 }

        // The screen is destroyed without an onDisappear (the AVPlayer
        // time-observer class of bug: a timer that survives its owner).
        model = nil
        let atTeardown = fake.readingTimeReports.count

        try await Task.sleep(for: .milliseconds(200))
        #expect(fake.readingTimeReports.count == atTeardown)
    }

    @Test("a closed reader never reports again")
    func closedReaderStopsReporting() async throws {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.readingTimeReportInterval = .milliseconds(10)
        model.load()
        await waitUntil(timeout: .seconds(5)) { fake.readingTimeReports.count >= 2 }

        model.onDisappear()
        try await Task.sleep(for: .milliseconds(50))
        let atClose = fake.readingTimeReports.count

        try await Task.sleep(for: .milliseconds(200))
        #expect(fake.readingTimeReports.count == atClose)
    }

    @Test("an idle reader stops accruing reading time, and resumes without back-filling")
    func idleReaderStopsAccruing() async throws {
        let fake = FakeReaderRepository()
        let permit = SessionWorkPermit()
        let clock = TestClock()
        let controller = ReadingSessionController(
            bookId: "test-book",
            repository: fake,
            workPermit: permit,
            now: clock.read
        )
        controller.reportInterval = .milliseconds(10)
        controller.start(ticket: try permit.begin(), chapterId: "ch-ah-1")
        await waitUntil(timeout: .seconds(5)) { controller.isAccruing }

        // Ten seconds of reading is ten seconds of reading time.
        clock.advance(10)
        await waitUntil(timeout: .seconds(5)) { fake.totalReportedMs >= 10_000 }
        #expect(fake.totalReportedMs == 10_000)

        // The reader walks away with the app open: wall time passes, activity does
        // not. Only the inactivity grace window is billed — never the five minutes
        // the app sat open on a table.
        let grace = Int(ReadingSessionController.inactivityThreshold * 1_000)
        clock.advance(ReadingSessionController.inactivityThreshold + 300)
        await waitUntil(timeout: .seconds(5)) { fake.totalReportedMs > 10_000 }
        try await Task.sleep(for: .milliseconds(100))
        let whileIdle = fake.totalReportedMs
        #expect(whileIdle == grace)

        try await Task.sleep(for: .milliseconds(150))
        #expect(fake.totalReportedMs == whileIdle)

        // Reading resumes: the idle gap is skipped, not back-filled.
        controller.markActivity()
        clock.advance(2)
        await waitUntil(timeout: .seconds(5)) { fake.totalReportedMs > whileIdle }
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.totalReportedMs == whileIdle + 2_000)
    }

    @Test("closing the reader posts its teardown writes even if the screen is released", .timeLimit(.minutes(1)))
    func teardownWritesSurviveRelease() async throws {
        let repository = TeardownRecordingRepository()
        let fake = repository.fake
        let clock = TestClock()
        var model: ReaderModel? = makeModel(chapterNumber: 2, repo: repository)
        model?.readingClock = clock.read
        model?.load()
        await waitForLoaded(try #require(model))
        await waitUntil(timeout: .seconds(5)) { model?.session.isAccruing == true }
        clock.advance(3)

        // Tapping Done sets `readingFlow = nil`: SwiftUI delivers onDisappear and
        // releases the `@State` model in the same teardown pass.
        model?.onDisappear()
        model = nil

        await repository.waitForTeardownWrites()
        #expect(fake.readingTimeReports.count == 1)
        #expect(fake.totalReportedMs == 3_000)
        #expect(fake.patchCursorCalls.count == 1)
    }

    // MARK: - 3. Reading-time accounting

    @Test("reading time the server did not record is made durable, once, and never re-billed")
    func unrecordedReadingTimeIsMadeDurable() async throws {
        let fake = FakeReaderRepository()
        fake.acceptsIncrements = false
        let permit = SessionWorkPermit()
        let clock = TestClock()
        let controller = ReadingSessionController(
            bookId: "test-book",
            repository: fake,
            workPermit: permit,
            now: clock.read
        )
        // No periodic ticks: reports are driven explicitly so the accounting is exact.
        controller.reportInterval = .seconds(600)
        let ticket = try permit.begin()
        controller.start(ticket: ticket, chapterId: "ch-ah-1")
        await waitUntil(timeout: .seconds(5)) { controller.isAccruing }

        clock.advance(3)
        controller.end(ticket: ticket)
        await controller.settle()
        #expect(fake.readingTimeReports.count == 1)
        #expect(fake.readingTimeReports.first?.deltaMs == 3_000)

        // The server did not take it, so the SYNC-03 outbox did — exactly once,
        // at its original size, still carrying the moment it was read so a drain
        // tomorrow morning still lands on today's reading day.
        #expect(fake.outboxEnqueues.map(\.deltaMs) == [3_000])
        // Owned durably now: keeping it banked as well would let a later post and
        // the drain both deliver it, and the deployed route adds every delivery.
        #expect(controller.unconfirmedMs == 0)

        // A second teardown has nothing left to answer for.
        controller.end(ticket: ticket)
        await controller.settle()
        #expect(fake.readingTimeReports.count == 1)
        #expect(fake.outboxEnqueues.count == 1)
    }

    @Test("reading time neither the server nor the outbox took stays banked, then is re-sent once")
    func unrecordedReadingTimeStaysBankedWhenNothingTakesIt() async throws {
        let fake = FakeReaderRepository()
        fake.acceptsIncrements = false
        fake.acceptsOutboxEnqueue = false
        let permit = SessionWorkPermit()
        let clock = TestClock()
        let controller = ReadingSessionController(
            bookId: "test-book",
            repository: fake,
            workPermit: permit,
            now: clock.read
        )
        controller.reportInterval = .seconds(600)
        let ticket = try permit.begin()
        controller.start(ticket: ticket, chapterId: "ch-ah-1")
        await waitUntil(timeout: .seconds(5)) { controller.isAccruing }

        clock.advance(3)
        controller.end(ticket: ticket)
        await controller.settle()
        #expect(fake.readingTimeReports.map(\.deltaMs) == [3_000])
        // Nothing took it, so it is kept rather than reported as recorded.
        #expect(controller.unconfirmedMs == 3_000)

        fake.acceptsIncrements = true
        controller.start(ticket: ticket, chapterId: "ch-ah-1")
        await controller.settle()
        controller.end(ticket: ticket)
        await controller.settle()
        // Re-sent at its original size: a retry never bills six seconds for three.
        #expect(fake.readingTimeReports.map(\.deltaMs) == [3_000, 3_000])
        #expect(controller.unconfirmedMs == 0)
    }

    @Test("reading time accrued after sign-out is held rather than billed to the next account")
    func readingTimeIsNotBilledToTheWrongAccount() async throws {
        let fake = FakeReaderRepository()
        let permit = SessionWorkPermit()
        let clock = TestClock()
        let controller = ReadingSessionController(
            bookId: "test-book",
            repository: fake,
            workPermit: permit,
            now: clock.read
        )
        controller.reportInterval = .seconds(600)
        let ticket = try permit.begin()
        controller.start(ticket: ticket, chapterId: "ch-ah-1")
        await waitUntil(timeout: .seconds(5)) { controller.isAccruing }

        clock.advance(8)
        // Account A signs out before the window is reported.
        permit.invalidate()
        controller.end(ticket: ticket)
        await controller.settle()

        // Nothing is TRANSMITTED: the post would be attributed to whoever is
        // signed in now.
        #expect(fake.readingTimeReports.isEmpty)
        #expect(fake.endSessionCalls.isEmpty)
        // But it is RECORDED, in account A's own outbox, so the eight seconds
        // account A really read are not silently lost with the popped reader.
        #expect(fake.outboxEnqueues.map(\.deltaMs) == [8_000])
        #expect(controller.unconfirmedMs == 0)
    }

    @Test("reading time accrued after sign-out is kept when the outbox refuses it too")
    func readingTimeSurvivesWhenNothingWillTakeItAfterSignOut() async throws {
        let fake = FakeReaderRepository()
        fake.acceptsOutboxEnqueue = false
        let permit = SessionWorkPermit()
        let clock = TestClock()
        let controller = ReadingSessionController(
            bookId: "test-book",
            repository: fake,
            workPermit: permit,
            now: clock.read
        )
        controller.reportInterval = .seconds(600)
        let ticket = try permit.begin()
        controller.start(ticket: ticket, chapterId: "ch-ah-1")
        await waitUntil(timeout: .seconds(5)) { controller.isAccruing }

        clock.advance(8)
        permit.invalidate()
        controller.end(ticket: ticket)
        await controller.settle()

        #expect(fake.readingTimeReports.isEmpty)
        #expect(controller.unconfirmedMs == 8_000)
    }

    // MARK: - 4. Honest offline / failure treatment

    @Test("a chapter unavailable offline says so honestly, with a way out")
    func offlineChapterSurfacesTheDesignedTreatment() async {
        let fake = FakeReaderRepository(chapterResponse: .failure(AppError.offline))
        let model = makeModel(repo: fake)
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .failed = model.phase { return true }
            return false
        }

        guard case .failed(let error) = model.phase else {
            Issue.record("Expected .failed phase")
            return
        }
        // Not a blank page, not an endless spinner, and not raw transport text.
        #expect(error.category == .connection)
        #expect(error.recovery == .retry)
        #expect(error.title == "You're Offline")
        #expect(error.message == "Check your connection and try again.")
    }

    @Test("a chapter that is genuinely gone is not reported as a network problem")
    func missingChapterIsReportedHonestly() async {
        let fake = FakeReaderRepository(chapterResponse: .failure(AppError.notFound))
        let model = makeModel(repo: fake)
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .failed = model.phase { return true }
            return false
        }

        guard case .failed(let error) = model.phase else {
            Issue.record("Expected .failed phase")
            return
        }
        #expect(error.category == .contentUnavailable)
    }

    @Test("a cancelled load leaves the reader loading rather than claiming failure")
    func cancelledLoadIsNotAFailure() async throws {
        let fake = FakeReaderRepository(chapterResponse: .failure(CancellationError()))
        let model = makeModel(repo: fake)
        model.load()
        try await Task.sleep(for: .milliseconds(100))

        if case .failed = model.phase {
            Issue.record("Cancellation must not be rendered as a failure")
        }
    }

    // MARK: - 5. Durable progress

    @Test("a failed cursor PATCH is retried instead of being silently dropped")
    func failedCursorPatchIsRetried() async throws {
        let fake = FakeReaderRepository()
        fake.patchCursorError = .server(code: "internal", message: "boom", requestId: nil)
        let model = makeModel(chapterNumber: 2, repo: fake)
        model.load()
        await waitForLoaded(model)

        model.didScrollToBlock(9, blockCount: 10, chapterId: "ch-ah-2")
        await waitUntil(timeout: .seconds(5)) { fake.patchCursorCalls.count == 1 }

        // The write failed. The reader's place must not be treated as committed.
        fake.patchCursorError = nil
        model.didScrollToBlock(9, blockCount: 10, chapterId: "ch-ah-2")

        await waitUntil(timeout: .seconds(5)) { fake.patchCursorCalls.count == 2 }
        #expect(fake.patchCursorCalls.count == 2)
    }
}
