import AIFeature
import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing

// CL-072 (invariants 14, 16), end to end: the direct post and the outbox replay of
// one listening interval, through the real `LiveAudioRepository` and the real
// `SyncEngine`, carry one key. It lives here because AppFeature is the one test
// target that links both; AIFeature's `ListeningIdempotencyKeyTests` drive the same
// identity from `AudioPlayerModel`. The reading half is W3's, at this base:
// `ReaderFeature/ReadingTimeIdempotencyKeyTests`.
@Suite("Listening idempotency key, drained", .serialized)
struct ListeningIdempotencyKeyTests {
    private static let path = "/book/me/reading-sessions"

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    @Test("the direct post and the row's replay through the real SyncEngine carry the identical key, and it passes the backend rule")
    func directAudioPostAndOutboxReplayCarryTheSameKey() async throws {
        let container = try makeContainer()
        let client = MockAPIClient()
        await client.setDefault(.failure(.offline))
        let repository = LiveAudioRepository(client: client, container: container, accountID: "account-a")
        let post = ReadingSessionAccrual.PendingPost(
            token: 7, deltaMs: 30_000, occurredAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        let key = ListeningSessionKey.mutationId(
            bookId: "b-atomic-habits", chapterNumber: 2, sessionId: "player-a", token: post.token
        )

        // The live post is refused, so the interval falls to the outbox.
        await #expect(throws: AppError.self) {
            try await repository.postAudioSessionEvent(
                event: "heartbeat",
                bookId: "b-atomic-habits",
                chapterNumber: 2,
                sessionId: nil,
                increment: KeyedListeningIncrement(post.increment, idempotencyKey: key)
            )
        }
        let durable = await repository.enqueueUnpostedListeningSession(
            bookId: "b-atomic-habits", chapterNumber: 2, sessionId: "player-a", post: post
        )
        #expect(durable)

        await client.setDefault(.success(Data("{}".utf8)))
        let engine = SyncEngine(apiClient: client, container: container)
        await engine.drainAndWait(userId: "account-a")

        let sent = await client.recordedEndpoints.filter { $0.path == Self.path }
        #expect(sent.count == 2)
        #expect(sent.map(\.idempotencyKey) == [key, key])
        let reader = ModelContext(container)
        let rows = try reader.fetch(FetchDescriptor<PendingMutation>())
        let left = rows.map { "\($0.statusRaw) \($0.lastError ?? "no error")" }
        let phase = await MainActor.run { "\(engine.status.phase) \(engine.status.lastError ?? "no code")" }
        #expect(left.isEmpty, "the replay was accepted; the engine read: \(phase)")
        #expect(key.count <= 256)
        #expect(key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil)
    }

    /// H6 (invariant 44), the listening half: the zone is captured by the accrual
    /// when the interval is measured, sent on the direct post, stored in the row
    /// and replayed verbatim by the real `SyncEngine` after the zone changed. The
    /// zones differ from the host's, so a send-time read could not pass.
    @Test("an interval measured in one zone is sent in that zone on the direct post and on the replay, under one key")
    func listeningIncrementCarriesTheZoneItWasMeasuredIn() async throws {
        let measured = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(TimeZone.current.identifier != measured.identifier)
        let container = try makeContainer()
        let client = MockAPIClient()
        await client.setDefault(.failure(.offline))
        let repository = LiveAudioRepository(client: client, container: container, accountID: "account-a")
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let post = try ReadingDayZone.$override.withValue(measured) {
            var accrual = ReadingSessionAccrual(startedAt: start)
            accrual.observeActivity(at: start.addingTimeInterval(30))
            let claimed = accrual.beginPost(at: start.addingTimeInterval(30))
            return try #require(claimed)
        }
        #expect(post.timezone == "Asia/Tokyo")
        let key = ListeningSessionKey.mutationId(
            bookId: "b-atomic-habits", chapterNumber: 2, sessionId: "player-z", token: post.token
        )
        await #expect(throws: AppError.self) {
            try await repository.postAudioSessionEvent(
                event: "heartbeat", bookId: "b-atomic-habits", chapterNumber: 2, sessionId: nil,
                increment: KeyedListeningIncrement(post.increment, idempotencyKey: key)
            )
        }
        #expect(await repository.enqueueUnpostedListeningSession(
            bookId: "b-atomic-habits", chapterNumber: 2, sessionId: "player-z", post: post
        ))

        await client.setDefault(.success(Data("{}".utf8)))
        let engine = SyncEngine(apiClient: client, container: container)
        await ReadingDayZone.$override.withValue(TimeZone(identifier: "Europe/Paris")) {
            await engine.drainAndWait(userId: "account-a")
        }
        let sent = await client.recordedEndpoints.filter { $0.path == Self.path }
        #expect(sent.map(\.idempotencyKey) == [key, key])
        let zones = try sent.map { endpoint -> String? in
            let body = try JSONSerialization.jsonObject(with: try #require(endpoint.httpBody)) as? [String: Any]
            return body?["timezone"] as? String
        }
        #expect(zones == ["Asia/Tokyo", "Asia/Tokyo"])
    }
}
