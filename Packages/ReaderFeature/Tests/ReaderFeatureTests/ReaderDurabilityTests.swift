import Testing
import Foundation
import os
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
        repo: FakeReaderRepository,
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
        // immediately after — backgrounding, a back tap, or a force quit.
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

        model?.didScrollToBlock(2, blockCount: 40, chapterId: "ch-ah-1")
        model?.onDisappear()
        try await Task.sleep(for: .milliseconds(50))
        // The process goes away mid-session — no further cooperation possible.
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

    @Test("a closed reading session is ended exactly once")
    func sessionEndedExactlyOnce() async throws {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.load()
        await waitUntil(timeout: .seconds(5)) { !fake.startSessionCalls.isEmpty }

        // SwiftUI can deliver onDisappear more than once for one presentation.
        model.onDisappear()
        model.onDisappear()

        await waitUntil(timeout: .seconds(5)) { !fake.endSessionCalls.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(fake.endSessionCalls.count == 1)
    }

    @Test("re-loading the reader ends the previous session before starting a new one")
    func reloadEndsPreviousSession() async throws {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.load()
        await waitUntil(timeout: .seconds(5)) { fake.startSessionCalls.count == 1 }

        // Rapid open/close/open: a retry or chapter re-entry re-runs load().
        model.load()
        await waitUntil(timeout: .seconds(5)) { fake.startSessionCalls.count == 2 }
        try await Task.sleep(for: .milliseconds(100))

        #expect(fake.endSessionCalls.count == 1)
    }

    @Test("heartbeats stop when the account session is invalidated (A → sign out → B)")
    func heartbeatsStopOnAccountInvalidation() async throws {
        let permit = SessionWorkPermit()
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake, permit: permit)
        model.heartbeatInterval = .milliseconds(10)
        model.load()
        await waitUntil(timeout: .seconds(5)) { fake.heartbeatCalls.count >= 2 }

        // Account A signs out: the session scope is invalidated.
        permit.invalidate()
        let atSignOut = fake.heartbeatCalls.count

        try await Task.sleep(for: .milliseconds(200))
        #expect(fake.heartbeatCalls.count == atSignOut)
    }

    @Test("no heartbeat outlives the reader that started it")
    func heartbeatsStopWhenTheReaderIsTornDown() async throws {
        let fake = FakeReaderRepository()
        var model: ReaderModel? = makeModel(repo: fake)
        model?.heartbeatInterval = .milliseconds(10)
        model?.load()
        await waitUntil(timeout: .seconds(5)) { fake.heartbeatCalls.count >= 2 }

        // The screen is destroyed without an onDisappear (the AVPlayer
        // time-observer class of bug: a timer that survives its owner).
        model = nil
        let atTeardown = fake.heartbeatCalls.count

        try await Task.sleep(for: .milliseconds(200))
        #expect(fake.heartbeatCalls.count == atTeardown)
    }

    @Test("a closed session never heartbeats again")
    func closedSessionStopsHeartbeating() async throws {
        let fake = FakeReaderRepository()
        let model = makeModel(repo: fake)
        model.heartbeatInterval = .milliseconds(10)
        model.load()
        await waitUntil(timeout: .seconds(5)) { fake.heartbeatCalls.count >= 2 }

        model.onDisappear()
        try await Task.sleep(for: .milliseconds(50))
        let atClose = fake.heartbeatCalls.count

        try await Task.sleep(for: .milliseconds(200))
        #expect(fake.heartbeatCalls.count == atClose)
    }

    @Test("an idle reader stops accruing reading time, and resumes on activity")
    func idleReaderStopsHeartbeating() async throws {
        let fake = FakeReaderRepository()
        let permit = SessionWorkPermit()
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000_000))
        let controller = ReadingSessionController(
            bookId: "test-book",
            repository: fake,
            workPermit: permit,
            now: { clock.withLock { $0 } }
        )
        controller.heartbeatInterval = .milliseconds(10)
        controller.start(chapterId: "ch-ah-1", ticket: try permit.begin())
        await waitUntil(timeout: .seconds(5)) { fake.heartbeatCalls.count >= 2 }

        // The reader walks away with the app open: wall time passes, activity
        // does not. Idle time must not be billed as reading time.
        clock.withLock { $0.addTimeInterval(ReadingSessionController.inactivityThreshold + 1) }
        try await Task.sleep(for: .milliseconds(60))
        let whileIdle = fake.heartbeatCalls.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(fake.heartbeatCalls.count == whileIdle)

        // Reading resumes: the same session picks the clock back up.
        controller.markActivity()
        await waitUntil(timeout: .seconds(5)) { fake.heartbeatCalls.count > whileIdle }
        #expect(fake.heartbeatCalls.count > whileIdle)
    }

    // MARK: - 3. Reading-time accounting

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

    @Test("a retryable cursor failure is queued for convergence, never dropped")
    func retryableCursorFailureIsQueued() async throws {
        let container = try makeDurableContainer()
        let client = MockAPIClient()
        await client.setDefault(
            .failure(.server(code: "internal", message: "boom", requestId: nil))
        )
        let repository = makeLiveRepository(client: client, container: container)

        // Neither applied nor lost: the advance is persisted for the outbox.
        // (True on both reachability branches — offline queues it too.)
        try await repository.patchBookCursor(bookId: "book-a", chapterId: "ch-a-2")

        let mutations = try container.mainContext.fetch(FetchDescriptor<PendingMutation>())
        #expect(mutations.count == 1)
        let mutation = try #require(mutations.first)
        #expect(mutation.kindRaw == MutationKind.progressCursor.rawValue)
        #expect(mutation.userId == "account-a")
        let payload = try mutation.decodePayload(as: QueuedCursor.self)
        #expect(payload.bookId == "book-a")
        #expect(payload.chapterId == "ch-a-2")
    }

    @Test("a cursor advance with nowhere durable to go reports failure instead of success")
    func cursorFailureWithoutStoreIsReported() async throws {
        let client = MockAPIClient()
        await client.setDefault(
            .failure(.server(code: "internal", message: "boom", requestId: nil))
        )
        let repository = makeLiveRepository(client: client, container: nil)

        await #expect(throws: (any Error).self) {
            try await repository.patchBookCursor(bookId: "book-a", chapterId: "ch-a-2")
        }
    }

    // MARK: - Live-repository helpers

    /// Mirrors the payload `LiveReaderRepository` queues for a cursor advance.
    private struct QueuedCursor: Codable {
        let bookId: String
        let chapterId: String
    }

    private func makeDurableContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    private func makeLiveRepository(
        client: MockAPIClient,
        container: ModelContainer?
    ) -> LiveReaderRepository {
        let suite = "ReaderDurabilityTests.\(UUID().uuidString)"
        return LiveReaderRepository(
            client: client,
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite)!),
            container: container,
            reachability: ReachabilityService(),
            accountID: "account-a"
        )
    }
}
