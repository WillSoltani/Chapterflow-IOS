import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import AIFeature

// CL-072 (invariants 14, 16). One measured listening interval carries one identity:
// the `AudioPlayerModel` post sends as `Idempotency-Key` the string the interval's
// outbox row is keyed on, whichever way that row came to be written. The drained
// half is `AppFeatureTests/ListeningIdempotencyKeyTests`: only AppFeature's test
// target links both this package and `SyncEngine`.

/// Plans come from the fake and writes reach the real repository, so the key under
/// test is the one the production `Endpoint` carries and the production row stores.
private actor KeyProbeRepository: AudioRepository {
    private let plans: FakeAudioRepository
    private let live: LiveAudioRepository
    private var gate: CheckedContinuation<Void, Never>?
    private let holdsPosts: Bool
    private(set) var isHoldingAPost = false

    init(plan: AudioNarrationPlan, client: MockAPIClient, container: ModelContainer, holdsPosts: Bool = false) {
        plans = FakeAudioRepository(plan: plan)
        live = LiveAudioRepository(client: client, container: container, accountID: "account-a")
        self.holdsPosts = holdsPosts
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        try await plans.fetchPlan(bookId: bookId, chapterNumber: chapterNumber)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: KeyedListeningIncrement
    ) async throws {
        if holdsPosts {
            isHoldingAPost = true
            await withCheckedContinuation { gate = $0 }
        }
        try await live.postAudioSessionEvent(
            event: event, bookId: bookId, chapterNumber: chapterNumber, sessionId: sessionId,
            increment: increment
        )
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await live.enqueueUnpostedListeningSession(
            bookId: bookId, chapterNumber: chapterNumber, sessionId: sessionId, post: post
        )
    }
}

@MainActor
@Suite("Listening idempotency key (CL-072)", .serialized)
struct ListeningIdempotencyKeyTests {

    private static let path = "/book/me/reading-sessions"

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([PendingMutation.self])
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    private func rows(_ container: ModelContainer) throws -> [PendingMutation] {
        try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
    }

    @Test("a refused post and the row it falls back to carry one key, built from the player's identity")
    func postAndOutboxRowShareTheKey() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let container = try makeContainer()
        let client = MockAPIClient()
        await client.setDefault(.failure(.offline))
        let clock = AudioListeningClock()
        let repository = KeyProbeRepository(plan: fixture.plan, client: client, container: container)
        let model = try await AudioListeningHarness.makeLoadedModel(clock: clock, repository: repository)
        AudioListeningHarness.beginSession(model)
        clock.advance(30)

        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        let sent = await client.recordedEndpoints.filter { $0.path == Self.path }
        let key = try #require(sent.first?.idempotencyKey, "the direct post carries a key")
        #expect(sent.count == 1)
        let row = try #require(try rows(container).first)
        #expect(row.mutationId == key)
        #expect(key == "audio-session:b-atomic-habits:1:\(model.listeningIdentity):1")

        await model.stopForSessionBoundary()
    }

    @Test("the chapter moving on while the post is in flight does not give the interval a second key")
    func chapterChangeKeepsTheOfferedKey() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let container = try makeContainer()
        let client = MockAPIClient()
        await client.setDefault(.failure(.offline))
        let clock = AudioListeningClock()
        let repository = KeyProbeRepository(
            plan: fixture.plan, client: client, container: container, holdsPosts: true
        )
        let model = try await AudioListeningHarness.makeLoadedModel(clock: clock, repository: repository)
        AudioListeningHarness.beginSession(model)
        clock.advance(30)

        model.postAccruedListening("heartbeat")
        for _ in 0..<2_000 where await !repository.isHoldingAPost {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await repository.isHoldingAPost)
        model.handle(.planLoaded(.makeFake(bookId: "b-atomic-habits", chapterNumber: 2), AudioTimeline(durations: [60])))
        await repository.release()
        await model.awaitSessionPosts()

        let sent = await client.recordedEndpoints.filter { $0.path == Self.path }
        let key = try #require(sent.first?.idempotencyKey)
        #expect(key.contains(":1:"), "the post named the chapter it was offered under")
        #expect(try rows(container).map(\.mutationId) == [key])

        await model.stopForSessionBoundary()
    }

    @Test("two intervals of one sitting never share a key")
    func distinctIntervalsGetDistinctKeys() {
        let first = ListeningSessionKey.mutationId(bookId: "b", chapterNumber: 1, sessionId: "player", token: 1)
        let second = ListeningSessionKey.mutationId(bookId: "b", chapterNumber: 1, sessionId: "player", token: 2)
        #expect(first != second)
    }

    /// The backend's rule: `app/app/api/book/_lib/idempotency-core.ts:46-74`, and the
    /// `bookId` bound from `me/reading-sessions/route.ts:37-60` (at most 120).
    @Test("a key is at most 256 characters with no whitespace or control character, on the longest and the oddest ids", arguments: [
        String(repeating: "b", count: 120),
        "book with spaces",
        "tab\tand\nnewline\u{07}bell",
        "no-break\u{00A0}space",
    ])
    func keysPassTheBackendRule(bookId: String) {
        let key = ListeningSessionKey.mutationId(
            bookId: bookId,
            chapterNumber: 9_999,
            sessionId: UUID().uuidString,
            token: UInt64.max
        )
        #expect(key.count <= 256)
        #expect(key.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        })
    }

    @Test("an ordinary id is unchanged, so the row format is what earlier builds wrote")
    func ordinaryIdsKeepTheFormat() {
        #expect(
            ListeningSessionKey.mutationId(bookId: "b-atomic-habits", chapterNumber: 3, sessionId: "abc", token: 4)
                == "audio-session:b-atomic-habits:3:abc:4"
        )
    }
}
