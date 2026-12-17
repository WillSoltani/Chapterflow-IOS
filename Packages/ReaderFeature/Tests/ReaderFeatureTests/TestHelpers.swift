import Testing
import Foundation
import os
import Models
import Networking
@testable import ReaderFeature

/// A controllable wall clock for reading-time accounting tests.
///
/// Reading time is measured against a clock, so asserting "exactly 3 seconds were
/// reported" against the real one would be asserting how fast the machine ran.
/// Tests drive this instead and get exact millisecond expectations.
final class TestClock: Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(start: Date = Date(timeIntervalSince1970: 1_000_000)) {
        state = OSAllocatedUnfairLock(initialState: start)
    }

    /// The clock closure to hand to the code under test.
    var read: @Sendable () -> Date {
        { self.state.withLock { $0 } }
    }

    /// Moves the clock forward by `seconds`.
    func advance(_ seconds: TimeInterval) {
        state.withLock { $0.addTimeInterval(seconds) }
    }
}

/// A one-shot gate a test can hold an async call open on.
///
/// Some guarantees are only observable *while* a write is in flight — "teardown
/// does not cancel a report that is already flying" is one. Sleeping and hoping
/// to land inside the window makes that test a coin flip; this makes it exact.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Whether anything is currently parked on the gate. Lets a test act at a
    /// precise moment instead of sleeping and hoping.
    var hasWaiter: Bool { lock.withLock { !waiters.isEmpty } }

    /// Suspends until ``open()`` is called. Returns immediately once open.
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// Releases every waiter, now and in future. Idempotent.
    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for continuation in pending { continuation.resume() }
    }
}

/// Polls `condition` every 5 ms on the main actor until it returns `true`.
/// Records a test failure if the condition is still false after `timeout` of checks.
///
/// The budget is counted in checks, not read from a clock. Package tests share one
/// main actor, and a synchronous sibling can hold it for seconds on a loaded CI
/// runner. A clock would charge that stall to work that never got a turn.
@MainActor
func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: () async -> Bool
) async {
    let interval = Duration.milliseconds(5)
    for _ in 0..<Int(timeout / interval) {
        if await condition() { return }
        try? await Task.sleep(for: interval)
    }
    if await condition() { return }
    Issue.record("waitUntil timed out after \(timeout)")
}

/// Preserves the preview fake's responses and signals the two recorded writes.
struct TeardownRecordingRepository: ReaderRepository {
    private enum Write: Hashable, Sendable {
        case report, cursor
    }

    let fake = FakeReaderRepository()
    private let writes = AsyncStream<Write>.makeStream()

    func waitForTeardownWrites() async {
        var pending: Set<Write> = [.report, .cursor]
        for await write in writes.stream {
            pending.remove(write)
            if pending.isEmpty { return }
        }
        Issue.record("teardown ended before recording \(pending)")
    }

    func getChapter(bookId: String, n: Int, mode: String?) async throws -> ChapterResponse {
        try await fake.getChapter(bookId: bookId, n: n, mode: mode)
    }

    func patchBookCursor(bookId: String, chapterId: String) async throws {
        try await fake.patchBookCursor(bookId: bookId, chapterId: chapterId)
        writes.continuation.yield(.cursor)
    }

    func startReadingSession(bookId: String, chapterId: String) async -> String? {
        await fake.startReadingSession(bookId: bookId, chapterId: chapterId)
    }

    func postReadingHeartbeat(
        bookId: String, chapterId: String, sessionId: String?, post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await fake.postReadingHeartbeat(bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post)
    }

    func endReadingSession(
        bookId: String, chapterId: String, sessionId: String?, post: ReadingSessionAccrual.PendingPost?
    ) async -> Bool {
        // Simulate a final report arriving later than the old assertion's 300 ms sleep.
        if post != nil {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return false }
        }
        let recorded = await fake.endReadingSession(
            bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post
        )
        if post != nil { writes.continuation.yield(.report) }
        return recorded
    }

    func enqueueUnpostedReadingSession(
        bookId: String, chapterId: String, sessionId: String, post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await fake.enqueueUnpostedReadingSession(bookId: bookId, chapterId: chapterId, sessionId: sessionId, post: post)
    }

    func pendingWriteCount() async -> Int { await fake.pendingWriteCount() }

    func getBookState(bookId: String) async throws -> BookStateResponse {
        try await fake.getBookState(bookId: bookId)
    }

    @MainActor
    func saveScrollPosition(bookId: String, chapterNumber: Int, blockIndex: Int) {
        fake.saveScrollPosition(bookId: bookId, chapterNumber: chapterNumber, blockIndex: blockIndex)
    }

    @MainActor
    func loadScrollPosition(bookId: String, chapterNumber: Int) -> Int? {
        fake.loadScrollPosition(bookId: bookId, chapterNumber: chapterNumber)
    }

    func getBookManifest(bookId: String) async throws -> BookManifest {
        try await fake.getBookManifest(bookId: bookId)
    }
}
