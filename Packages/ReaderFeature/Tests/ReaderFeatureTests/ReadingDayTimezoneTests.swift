import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import ReaderFeature

// H6 (OD-29 client adoption of CL-046; invariants 44 and 46), the reading half,
// end to end: the reader's `ReadingSessionController`, the real
// `LiveReaderRepository` over a real in-memory store, and the real `SyncEngine`
// drain. Only the transport is a `MockAPIClient`.
//
// The zones are chosen to differ from the host's own (`TimeZone.current`): an
// implementation that read the zone at send time would then show the host's
// zone or the replay's, never the measured one.
//
// Contract: W2-BE-READING-DAY at backend `f6c776d` (the owning branch, preamble §12):
// `me/reading-sessions/route.ts:59-84` reads an optional `timezone` and treats an
// invalid one as absent; `_contracts/native-contract-registry.ts:1350-1363` is the
// 200 below. The deployed server (`ef6f6a7ee`) ignores the field until W8.
@MainActor
@Suite("Reading day: the zone rides with the reading interval (H6)", .serialized)
struct ReadingDayTimezoneTests {

    private static let path = "/book/me/reading-sessions"
    private static let measuredZone = TimeZone(identifier: "Asia/Tokyo")!
    private static let replayZone = TimeZone(identifier: "Europe/Paris")!

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    private func repository(_ client: MockAPIClient, container: ModelContainer) -> LiveReaderRepository {
        LiveReaderRepository(
            client: client,
            store: KeyValueStore(defaults: UserDefaults(suiteName: "zone.\(UUID().uuidString)")!),
            container: container,
            isConnected: { true },
            accountID: "account-a",
            workPermit: SessionWorkPermit()
        )
    }

    /// Reads `seconds` under `live`, then leaves the foreground: the path that
    /// posts live and, when the post is refused, leaves an outbox row.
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

    private func sentBodies(_ client: MockAPIClient) async throws -> [(key: String?, body: [String: Any])] {
        try await client.recordedEndpoints.filter { $0.path == Self.path }.map { endpoint in
            let data = try #require(endpoint.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (endpoint.idempotencyKey, body)
        }
    }

    @Test("an interval measured in one zone is sent in that zone live and on the replay, under one key")
    func incrementCarriesTheZoneItWasMeasuredIn() async throws {
        #expect(TimeZone.current.identifier != Self.measuredZone.identifier)
        let container = try makeContainer()
        let liveClient = MockAPIClient()
        await liveClient.setStub(.failure(.server(code: "internal", message: "down", requestId: nil)), for: Self.path)
        try await ReadingDayZone.$override.withValue(Self.measuredZone) {
            try await readThenBackground(repository(liveClient, container: container), seconds: 30)
        }
        let live = try await sentBodies(liveClient)
        #expect(live.count == 1)
        #expect(live.first?.body["timezone"] as? String == "Asia/Tokyo")

        // The reader flies to Paris; the outbox replays the row there.
        let drainClient = MockAPIClient()
        await drainClient.setStub(.success(Data("{}".utf8)), for: Self.path)
        await ReadingDayZone.$override.withValue(Self.replayZone) {
            await SyncEngine(apiClient: drainClient, container: container).drainAndWait(userId: "account-a")
        }
        let replayed = try await sentBodies(drainClient)
        #expect(replayed.count == 1)
        #expect(replayed.first?.body["timezone"] as? String == "Asia/Tokyo")
        // The zone never changes the identity of the interval.
        let liveKey = try #require(live.first?.key)
        #expect(replayed.first?.key == liveKey)
        #expect(!liveKey.contains("Tokyo"))
    }

    /// The foreground heartbeat claims its interval with `beginPost`, which is
    /// where the zone is captured. A refused heartbeat re-sends the SAME interval
    /// on the next tick; after the reader's zone changed it still says where it
    /// was measured.
    @Test("a heartbeat carries the zone it was measured in, and its retry keeps it after the zone changes")
    func heartbeatCarriesItsMeasuredZoneThroughARetry() async throws {
        let container = try makeContainer()
        let client = MockAPIClient()
        await client.setStub(.failure(.server(code: "internal", message: "down", requestId: nil)), for: Self.path)
        let permit = SessionWorkPermit()
        let clock = TestClock()
        let controller = ReadingSessionController(
            bookId: "atomic-habits", repository: repository(client, container: container), workPermit: permit, now: clock.read
        )
        controller.reportInterval = .seconds(3_600)
        let ticket = try permit.begin()
        controller.start(ticket: ticket, chapterId: "ch-ah-1")
        clock.advance(30)
        controller.markActivity()

        await ReadingDayZone.$override.withValue(Self.measuredZone) {
            await controller.reportNow(ticket: ticket)
        }
        let measured = try await sentBodies(client)
        await ReadingDayZone.$override.withValue(Self.replayZone) {
            await controller.reportNow(ticket: ticket)
        }

        let sent = try await sentBodies(client)
        #expect(!measured.isEmpty, "the heartbeat posted live")
        #expect(sent.count > measured.count, "the refused heartbeat is sent again on the next tick")
        #expect(sent.allSatisfy { $0.body["timezone"] as? String == "Asia/Tokyo" }, "\(sent.map(\.body))")
        #expect(Set(sent.map(\.key)).count == 1, "the retry is the same interval under the same key")
        controller.end(ticket: ticket, leavingForeground: true)
        await controller.settle()
    }

    @Test("a zone with no IANA name is never sent: the field is omitted live and on the replay")
    func nonIANAZoneIsOmitted() async throws {
        let container = try makeContainer()
        let liveClient = MockAPIClient()
        await liveClient.setStub(.failure(.offline), for: Self.path)
        try await ReadingDayZone.$override.withValue(TimeZone(secondsFromGMT: 19_800)) {
            try await readThenBackground(repository(liveClient, container: container), seconds: 30)
        }
        let drainClient = MockAPIClient()
        await drainClient.setStub(.success(Data("{}".utf8)), for: Self.path)
        await SyncEngine(apiClient: drainClient, container: container).drainAndWait(userId: "account-a")
        let sent = try await sentBodies(liveClient) + sentBodies(drainClient)
        #expect(!sent.isEmpty)
        #expect(sent.allSatisfy { $0.body["timezone"] == nil })
        #expect(sent.allSatisfy { $0.body["deltaMs"] != nil })
    }

    @Test("a row queued before this build replays without a zone")
    func legacyRowReplaysWithoutZone() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        // The payload JSON an earlier build wrote: no `timezone` key.
        let legacy = #"{"event":"end","bookId":"atomic-habits","chapterId":"ch-ah-1","sessionId":"s1","deltaMs":30000,"occurredAt":780000000}"#
        context.insert(PendingMutation(
            mutationId: "reading-session:atomic-habits:ch-ah-1:s1:1",
            userId: "account-a",
            kindRaw: MutationKind.readingSession.rawValue,
            payloadJSON: legacy
        ))
        try context.save()
        let drainClient = MockAPIClient()
        await drainClient.setStub(.success(Data("{}".utf8)), for: Self.path)
        await ReadingDayZone.$override.withValue(Self.replayZone) {
            await SyncEngine(apiClient: drainClient, container: container).drainAndWait(userId: "account-a")
        }
        let sent = try await sentBodies(drainClient)
        #expect(sent.count == 1)
        #expect(sent.first?.body["timezone"] == nil)
    }

    @Test("the reading-session 200 decodes dayKey and readingDayTimezone as optional; trackedMinutesToday names dayKey")
    func readingSessionResponseDecodesTheReaderDay() throws {
        // `_contracts/native-contract-registry.ts:1350-1363` at `f6c776d`.
        let zoned = Data(#"{"readingDay":{"userId":"user-synthetic","dayKey":"2026-09-26","totalActiveMs":60000,"updatedAt":"2026-09-27T02:30:00.000Z","lastActivityAt":"2026-09-27T02:30:00.000Z","timezone":"America/Toronto"},"trackedMinutesToday":1,"dayKey":"2026-09-26","readingDayTimezone":"America/Toronto"}"#.utf8)
        let response = try JSONCoding.decoder.decode(ReadingSessionAcceptedResponse.self, from: zoned)
        #expect(response.dayKey == "2026-09-26")
        #expect(response.readingDayTimezone == "America/Toronto")
        #expect(response.trackedMinutesToday == 1)
        // The deployed 200 (`ef6f6a7ee` `reading-sessions/route.ts:144-147`): neither field.
        let deployed = Data(#"{"readingDay":{"totalActiveMs":60000},"trackedMinutesToday":1}"#.utf8)
        let before = try JSONCoding.decoder.decode(ReadingSessionAcceptedResponse.self, from: deployed)
        #expect(before.dayKey == nil)
        #expect(before.readingDayTimezone == nil)
    }

    /// Invariant 45: the dashboard and streak GETs carry the current IANA zone on
    /// every production caller. The factories default to it, and the guard below
    /// proves no production caller overrides that default.
    @Test("dashboard and streak fetches send the device's IANA zone, and never a non-IANA one")
    func dashboardAndStreakFetchesSendTheIANAZone() throws {
        let tokyo = [URLQueryItem(name: "timezone", value: "Asia/Tokyo")]
        ReadingDayZone.$override.withValue(Self.measuredZone) {
            #expect(Endpoints.getDashboard().query == tokyo)
            #expect(Endpoints.getStreak().query == tokyo)
        }
        ReadingDayZone.$override.withValue(TimeZone(secondsFromGMT: 19_800)) {
            #expect(Endpoints.getDashboard().query.isEmpty)
            #expect(Endpoints.getStreak().query.isEmpty)
        }
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var calls: [String] = []
        for package in try FileManager.default.contentsOfDirectory(atPath: packages.path) {
            let sources = packages.appending(path: package).appending(path: "Sources")
            guard let walker = FileManager.default.enumerator(atPath: sources.path) else { continue }
            while let file = walker.nextObject() as? String {
                guard file.hasSuffix(".swift") else { continue }
                let text = try String(contentsOf: sources.appending(path: file), encoding: .utf8)
                for marker in ["Endpoints.getDashboard(", "Endpoints.getStreak("] {
                    var rest = text[...]
                    while let hit = rest.range(of: marker) {
                        calls.append("\(package)/\(file) \(marker)\(rest[hit.upperBound...].prefix(1))")
                        rest = rest[hit.upperBound...]
                    }
                }
            }
        }
        // EngagementRepository's two reads and the profile's streak read.
        #expect(calls.count >= 3, "\(calls)")
        #expect(calls.allSatisfy { $0.hasSuffix("()") }, "a production caller overrides the zone: \(calls)")
    }

    @Test("only IANA names pass the zone rule")
    func zoneRule() {
        #expect(ReadingDayZone.identifier(of: TimeZone(identifier: "America/Toronto")!) == "America/Toronto")
        #expect(ReadingDayZone.identifier(of: .gmt) != nil)
        #expect(ReadingDayZone.identifier(of: TimeZone(secondsFromGMT: 19_800)!) == nil)
        #expect(ReadingDayZone.identifier(of: TimeZone(identifier: "EST")!) == nil)
    }
}
