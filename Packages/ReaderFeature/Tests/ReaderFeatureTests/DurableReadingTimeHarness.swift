import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import ReaderFeature

// WP-CONTRACT-03 — the shared harness for ``DurableReadingTimeTests``.
//
// Extracted from the suite file so both stay inside the 600-line file budget.
// Harness only: every assertion lives beside the test that makes it. Content
// and session I/O are faked; the DURABILITY path under test is production code
// writing into a real SwiftData container.

extension DurableReadingTimeTests {
    // MARK: - Harness

    final class Clock: @unchecked Sendable {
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
    final class OneShotGate: @unchecked Sendable {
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
    actor RecordingClient: APIClientProtocol {
        private(set) var bodies: [Data] = []

        func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
            if let body = endpoint.httpBody { bodies.append(body) }
            return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
        }
    }

    /// Content and session I/O are faked; the DURABILITY path is production
    /// code — `enqueueUnpostedReadingSession` is forwarded to the real
    /// ``LiveReaderRepository`` writing into a real SwiftData container.
    struct OutboxBackedRepository: ReaderRepository {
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

        func pendingWriteCount() async -> Int {
            await live.pendingWriteCount()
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
            sessionId: String,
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

    func makeContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV7.models)
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    func readingRows(_ container: ModelContainer) throws -> [PendingMutation] {
        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        return rows.filter { $0.kind == .readingSession }
    }

    /// Loads a reader whose session posts always fail (offline), banks
    /// `seconds` of observed reading, and tears the model down.
    func readOfflineThenTearDown(
        container: ModelContainer,
        clock: Clock,
        seconds: TimeInterval,
        serverSessionId: String? = "fake-session-id"
    ) async -> FakeReaderRepository {
        let (model, content) = await readOffline(
            container: container,
            clock: clock,
            seconds: seconds,
            serverSessionId: serverSessionId
        )
        model.onDisappear()
        await waitUntil(timeout: .seconds(5)) { !content.endSessionCalls.isEmpty }
        return content
    }

    /// Loads a reader whose session posts always fail (offline) and banks
    /// `seconds` of observed reading, WITHOUT tearing the model down.
    func readOffline(
        container: ModelContainer,
        clock: Clock,
        seconds: TimeInterval,
        scrollSaveDelay: Duration = .milliseconds(500),
        beforeEndSession: (@Sendable () async -> Void)? = nil,
        serverSessionId: String? = "fake-session-id"
    ) async -> (model: ReaderModel, content: FakeReaderRepository) {
        let suite = "DurableReadingTimeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let content = FakeReaderRepository()
        content.acceptsIncrements = false          // offline / server refused
        // `nil` reproduces the deployed reality that the route issues no
        // session identity, so the reader has nothing but its own.
        content.startSessionId = serverSessionId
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
}
