import Testing
import Foundation
import CoreKit
import Models
import Persistence
import Networking
import SwiftData
@testable import ReaderFeature

// MARK: - Reader repository durability

/// WP-READER-02, transport half: what `LiveReaderRepository` actually puts on the
/// wire, and what it does when the wire says no.
///
/// Connectivity is injected in every test here. A live `ReachabilityService`
/// answers "offline" until `NWPathMonitor` delivers its first path update, so
/// tests that leave it to the machine silently take the offline branch — and the
/// online branches they were written for get no coverage at all.
@Suite("Reader repository durability")
@MainActor
struct ReaderRepositoryDurabilityTests {

    @Test("a retryable cursor failure while online is queued for convergence, never dropped")
    func retryableCursorFailureIsQueued() async throws {
        let container = try makeDurableContainer()
        let client = MockAPIClient()
        await client.setDefault(
            .failure(.server(code: "internal", message: "boom", requestId: nil))
        )
        // Explicitly online, so this exercises the retryable-failure branch and
        // not the pre-existing offline one.
        let repository = makeLiveRepository(client: client, container: container, isConnected: { true })

        // Neither applied nor lost: the advance is persisted for the outbox.
        try await repository.patchBookCursor(bookId: "book-a", chapterId: "ch-a-2")

        // The write really was attempted — an offline short-circuit would have
        // queued the same mutation without ever calling the server.
        let attempted = await client.recordedEndpoints
        #expect(attempted.contains { $0.path == "/book/me/books/book-a/state" })

        let mutations = try container.mainContext.fetch(FetchDescriptor<PendingMutation>())
        #expect(mutations.count == 1)
        let mutation = try #require(mutations.first)
        #expect(mutation.kindRaw == MutationKind.progressCursor.rawValue)
        #expect(mutation.userId == "account-a")
        let payload = try mutation.decodePayload(as: QueuedCursor.self)
        #expect(payload.bookId == "book-a")
        #expect(payload.chapterId == "ch-a-2")
    }

    @Test("an offline cursor advance is queued without attempting the write")
    func offlineCursorAdvanceIsQueued() async throws {
        let container = try makeDurableContainer()
        let client = MockAPIClient()
        let repository = makeLiveRepository(client: client, container: container, isConnected: { false })

        try await repository.patchBookCursor(bookId: "book-a", chapterId: "ch-a-2")

        let attempted = await client.recordedEndpoints
        #expect(attempted.isEmpty)
        let mutations = try container.mainContext.fetch(FetchDescriptor<PendingMutation>())
        #expect(mutations.count == 1)
    }

    @Test("a cursor advance the server applied is not also queued")
    func appliedCursorAdvanceIsNotQueued() async throws {
        let container = try makeDurableContainer()
        let client = MockAPIClient()
        try await client.setStub(
            BookStateResponse(
                state: BookUserBookState(
                    currentChapterId: "ch-a-2",
                    completedChapterIds: [],
                    unlockedChapterIds: ["ch-a-1", "ch-a-2"],
                    chapterScores: [:],
                    chapterCompletedAt: [:],
                    lastReadChapterId: "ch-a-2",
                    lastOpenedAt: nil
                ),
                applicationStates: nil
            ),
            for: "/book/me/books/book-a/state"
        )
        let repository = makeLiveRepository(client: client, container: container, isConnected: { true })

        try await repository.patchBookCursor(bookId: "book-a", chapterId: "ch-a-2")

        let mutations = try container.mainContext.fetch(FetchDescriptor<PendingMutation>())
        #expect(mutations.isEmpty)
    }

    @Test("a cursor advance with nowhere durable to go reports failure instead of success")
    func cursorFailureWithoutStoreIsReported() async throws {
        let client = MockAPIClient()
        await client.setDefault(
            .failure(.server(code: "internal", message: "boom", requestId: nil))
        )
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { true })

        await #expect(throws: (any Error).self) {
            try await repository.patchBookCursor(bookId: "book-a", chapterId: "ch-a-2")
        }
    }

    // MARK: - 6. Reading-time transport

    @Test("reading time is reported in the shape the deployed route accepts")
    func readingTimeMatchesTheDeployedContract() async throws {
        let client = MockAPIClient()
        await client.setDefault(.success(Data("{}".utf8)))
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { true })

        let occurredAt = Date(timeIntervalSince1970: 1_700_000_000)
        let accepted = await repository.postReadingHeartbeat(
            bookId: "book-a",
            chapterId: "ch-a-1",
            sessionId: "session-a",
            post: makePost(deltaMs: 42_000, occurredAt: occurredAt)
        )
        #expect(accepted)

        let endpoint = try #require(await client.recordedEndpoints.first)
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/reading-sessions")

        // The deployed route reads exactly these keys and rejects a body without
        // `deltaMs` with 400 invalid_input.
        struct Body: Decodable {
            let bookId: String
            let deltaMs: Int
            let occurredAt: String
        }
        let body = try JSONDecoder().decode(Body.self, from: #require(endpoint.httpBody))
        #expect(body.bookId == "book-a")
        #expect(body.deltaMs == 42_000)
        #expect(body.occurredAt.hasPrefix("2023-11-14"))
    }

    @Test("a rejected reading-time report records nothing, so the caller keeps it")
    func rejectedReadingTimeRecordsNothing() async throws {
        let client = MockAPIClient()
        await client.setDefault(
            .failure(.server(code: "internal", message: "boom", requestId: nil))
        )
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { true })

        let accepted = await repository.postReadingHeartbeat(
            bookId: "book-a",
            chapterId: "ch-a-1",
            sessionId: "session-a",
            post: makePost(deltaMs: 42_000)
        )
        // Not accepted → the caller keeps it banked and re-offers the SAME
        // interval, rather than counting it as recorded.
        #expect(!accepted)
    }

    @Test("a reading-time report cancelled in flight is never sent a second time")
    func cancelledReadingTimeIsNotReReported() async throws {
        // The failure this exists for: the POST reached the Lambda and the server
        // committed the minutes, then the reader tapped Done and the request was
        // cancelled. Answering 0 here is what makes the caller restore the delta
        // and re-send it — and the route accepts no idempotency key, so the server
        // credits the same window twice. Cancellation is not rejection.
        let client = CancellingAPIClient(.cancellation)
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { true })

        let accepted = await repository.postReadingHeartbeat(
            bookId: "book-a",
            chapterId: "ch-a-1",
            sessionId: "session-a",
            post: makePost(deltaMs: 30_000)
        )

        #expect(
            accepted,
            "a cancelled report was treated as rejected; the same 30 s would be billed twice"
        )
        #expect(await client.attempts == 1)
    }

    @Test("a client that surfaces URLError.cancelled is treated the same way")
    func cancelledURLErrorIsNotReReported() async throws {
        let client = CancellingAPIClient(.urlCancelled)
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { true })

        let accepted = await repository.postReadingHeartbeat(
            bookId: "book-a",
            chapterId: "ch-a-1",
            sessionId: "session-a",
            post: makePost(deltaMs: 30_000)
        )

        #expect(accepted)
    }

    @Test("a report cancelled before anything was sent stays owed to the reader")
    func reportCancelledBeforeSendingStaysPending() async throws {
        // The other side of the policy: nothing went on the wire, so nothing can
        // have been recorded, and dropping the time here would lose reading the
        // reader really did — the loss-over-inflation trade only applies once the
        // request is actually in flight.
        let client = MockAPIClient()
        await client.setDefault(.success(Data("{}".utf8)))
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { true })

        let gate = AsyncGate()
        let report = Task { () -> Bool in
            await gate.wait()
            return await repository.postReadingHeartbeat(
                bookId: "book-a",
                chapterId: "ch-a-1",
                sessionId: "session-a",
                post: makePost(deltaMs: 30_000)
            )
        }
        // Park the task before the call, cancel it there, then let it through: the
        // report starts life cancelled rather than racing the cancellation.
        await waitUntil(timeout: .seconds(5)) { gate.hasWaiter }
        report.cancel()
        gate.open()

        // Nothing was sent, so the time is provably still owed: not accepted.
        #expect(await report.value == false)
        #expect(await client.recordedEndpoints.isEmpty)
    }

    @Test("an offline reading-time report is not sent and records nothing")
    func offlineReadingTimeRecordsNothing() async throws {
        let client = MockAPIClient()
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { false })

        let accepted = await repository.postReadingHeartbeat(
            bookId: "book-a",
            chapterId: "ch-a-1",
            sessionId: "session-a",
            post: makePost(deltaMs: 42_000)
        )
        #expect(!accepted)
        #expect(await client.recordedEndpoints.isEmpty)
    }

    @Test("a delta below the route's minimum is never sent")
    func subMillisecondReadingTimeIsNotSent() async throws {
        let client = MockAPIClient()
        await client.setDefault(.success(Data("{}".utf8)))
        let repository = makeLiveRepository(client: client, container: nil, isConnected: { true })

        // The endpoint factory refuses the body before transport, so a request
        // the deployed validator would answer 400 is never built.
        let accepted = await repository.postReadingHeartbeat(
            bookId: "book-a",
            chapterId: "ch-a-1",
            sessionId: "session-a",
            post: makePost(deltaMs: 0)
        )
        #expect(!accepted)
        #expect(await client.recordedEndpoints.isEmpty)
    }

    /// One measured increment, minted the way the accrual would.
    private func makePost(
        deltaMs: Int,
        occurredAt: Date = Date()
    ) -> ReadingSessionAccrual.PendingPost {
        ReadingSessionAccrual.PendingPost(token: 1, deltaMs: deltaMs, occurredAt: occurredAt)
    }

    // MARK: - Live-repository helpers

    /// Mirrors the payload `LiveReaderRepository` queues for a cursor advance.
    private struct QueuedCursor: Codable {
        let bookId: String
        let chapterId: String
    }

    private func makeDurableContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    /// - Parameter isConnected: the connectivity the repository sees. Injected
    ///   rather than read from a live `ReachabilityService`, whose `NWPathMonitor`
    ///   reports "offline" until its first path update lands — which would send
    ///   every one of these tests down the offline branch and leave the online
    ///   ones with no coverage at all.
    private func makeLiveRepository(
        client: any APIClientProtocol,
        container: ModelContainer?,
        isConnected: @escaping @Sendable () -> Bool
    ) -> LiveReaderRepository {
        let suite = "ReaderDurabilityTests.\(UUID().uuidString)"
        return LiveReaderRepository(
            client: client,
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite)!),
            container: container,
            reachability: ReachabilityService(),
            accountID: "account-a",
            connectivityCheck: isConnected
        )
    }
}

// MARK: - Cancellation test double

/// An `APIClientProtocol` whose every request fails the way a cancelled one does.
///
/// `MockAPIClient` can only throw `AppError`, and the case under test is the one
/// failure that is deliberately *not* an `AppError`: `APIClient` normalises a
/// cancelled transport into `CancellationError`, because a cancelled request is
/// the one whose outcome the client does not know.
private actor CancellingAPIClient: APIClientProtocol {

    enum Failure: Sendable {
        /// What `APIClient` throws for a cancelled transport.
        case cancellation
        /// What a client that does not normalise cancellation would surface.
        case urlCancelled
    }

    private let failure: Failure
    /// How many requests reached this client.
    private(set) var attempts = 0

    init(_ failure: Failure) { self.failure = failure }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        attempts += 1
        throw thrownError
    }

    func sendData(_ endpoint: Endpoint) async throws -> Data {
        attempts += 1
        throw thrownError
    }

    private var thrownError: any Error {
        switch failure {
        case .cancellation: return CancellationError()
        case .urlCancelled: return URLError(.cancelled)
        }
    }
}
