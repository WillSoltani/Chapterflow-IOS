import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import ReaderFeature

// CL-018 / invariant 29 — one measured interval carries ONE `Idempotency-Key` on
// every path that can post it. The live post sent
// `reading-session:<sessionId>:<token>` while the outbox row it falls back to —
// and that the SYNC-03 drain sends as `snapshot.mutationId` — is
// `reading-session:<bookId>:<chapterId>:<sessionId>:<token>`. Two keys for one
// interval mean no server-side dedupe can ever recognise the second delivery.
//
// Production code end to end: the `ReadingSessionController` the reader owns, the
// real `LiveReaderRepository` writing into a real in-memory SwiftData container,
// and the real `SyncEngine` drain, as `DurableReadingTimeHarness` does it. Only
// the transport is a `MockAPIClient`, which records the key each request carried.

@MainActor
@Suite("Reading-time idempotency key (CL-018)", .serialized)
struct ReadingTimeIdempotencyKeyTests {

    private static let path = "/book/me/reading-sessions"

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV7.models)
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    private func readingRows(_ container: ModelContainer) throws -> [PendingMutation] {
        try ModelContext(container).fetch(FetchDescriptor<PendingMutation>()).filter { $0.kind == .readingSession }
    }

    private func repository(_ client: MockAPIClient, container: ModelContainer) -> LiveReaderRepository {
        LiveReaderRepository(
            client: client,
            store: KeyValueStore(defaults: UserDefaults(suiteName: "idem.\(UUID().uuidString)")!),
            container: container,
            isConnected: { true },
            accountID: "account-a",
            workPermit: SessionWorkPermit()
        )
    }

    /// Reads `seconds` under `live`, then leaves the foreground — the path that
    /// both posts live and leaves a row.
    private func readThenBackground(_ live: LiveReaderRepository, seconds: TimeInterval) async throws {
        let permit = SessionWorkPermit()
        let clock = TestClock()
        let controller = ReadingSessionController(
            bookId: "atomic-habits", repository: live, workPermit: permit, now: clock.read
        )
        controller.reportInterval = .seconds(3_600)
        controller.start(ticket: try permit.begin(), chapterId: "ch-ah-1")
        clock.advance(seconds)
        controller.markActivity()
        controller.end(ticket: try permit.begin(), leavingForeground: true)
        await controller.settle()
    }

    private func keys(_ client: MockAPIClient) async -> [String?] {
        await client.recordedEndpoints.filter { $0.path == Self.path }.map(\.idempotencyKey)
    }

    // MARK: - T

    @Test("the live post and the outbox drain carry the same Idempotency-Key for one interval")
    func livePostAndOutboxDrainCarryTheSameKey() async throws {
        let container = try makeContainer()
        let liveClient = MockAPIClient()
        // The server refuses the live attempt, so the interval is the drain's too.
        await liveClient.setStub(.failure(.server(code: "internal", message: "down", requestId: nil)), for: Self.path)
        try await readThenBackground(repository(liveClient, container: container), seconds: 30)

        let liveKeys = await keys(liveClient)
        #expect(liveKeys.count == 1, "the interval was not offered live exactly once")
        let liveKey = try #require(liveKeys.first ?? nil)
        let rowId = try #require(try readingRows(container).first?.mutationId, "the refused interval left no outbox row")
        #expect(try readingRows(container).count == 1)

        let drainClient = MockAPIClient()
        await drainClient.setStub(.success(Data("{}".utf8)), for: Self.path)
        let engine = SyncEngine(apiClient: drainClient, container: container)
        await engine.drainAndWait(userId: "account-a")

        let drainKeys = await keys(drainClient)
        #expect(drainKeys.count == 1)
        let drainKey = try #require(drainKeys.first ?? nil)
        #expect(drainKey == rowId)
        #expect(liveKey == drainKey, "one interval went out under two keys: live \(liveKey), drain \(drainKey)")
    }

    @Test("an accepted background post retires its staged row, so the drain sends nothing")
    func acceptedBackgroundPostRetiresTheStagedRow() async throws {
        let container = try makeContainer()
        let liveClient = MockAPIClient()
        await liveClient.setStub(.success(Data("{}".utf8)), for: Self.path)
        try await readThenBackground(repository(liveClient, container: container), seconds: 30)

        #expect(await keys(liveClient).count == 1)
        #expect(try readingRows(container).isEmpty, "the accepted interval's row was left for the drain to send again")

        let drainClient = MockAPIClient()
        await drainClient.setStub(.success(Data("{}".utf8)), for: Self.path)
        await SyncEngine(apiClient: drainClient, container: container).drainAndWait(userId: "account-a")
        #expect(await keys(drainClient).isEmpty)
    }
}
