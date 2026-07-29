import Testing
import Foundation
import CoreKit
import Models
import Persistence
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

    // MARK: - 3. Durable progress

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
