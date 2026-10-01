import Testing
import Foundation
import SwiftData
@testable import EngagementFeature
import CoreKit
import Models
import Networking
import Persistence

// CL-111 (invariant 15): a cached engagement value is served WITH the time the
// server answered and `isFromCache`, and the offline arm never re-stamps that
// time. RED at the base: every offline arm wrote `storedAt: Date()` and
// returned the bare value, so a days-old answer read as fresh and suppressed
// the next refresh for a whole TTL.

/// Online it serves the deployed shapes; offline every request fails the way
/// the live client reports a missing network.
private final class SwitchableClient: APIClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var online = true
    private var down = false
    private var count = 0
    var isOnline: Bool {
        get { lock.lock(); defer { lock.unlock() }; return online }
        set { lock.lock(); online = newValue; lock.unlock() }
    }
    var serverDown: Bool {
        get { lock.lock(); defer { lock.unlock() }; return down }
        set { lock.lock(); down = newValue; lock.unlock() }
    }
    var requests: Int { lock.lock(); defer { lock.unlock() }; return count }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let (up, isDown) = lock.withLock { () -> (Bool, Bool) in
            count += 1
            return (online, down)
        }
        guard up else { throw AppError.offline }
        if isDown { throw AppError.server(code: "server_error", message: "", requestId: nil) }
        let body: Data
        switch endpoint.path {
        case "/book/me/tier": body = Data(#"{"currentTier":"analyst","nextTier":null,"tiers":[]}"#.utf8)
        case "/book/me/shop": body = Data(#"{"items":[],"balance":140,"currentTier":"reader"}"#.utf8)
        case "/book/me/badges": body = Data(#"{"awards":[{"badgeId":"first-chapter","earnedAt":"2026-09-20T10:00:00Z"}]}"#.utf8)
        case "/book/me/flow-points": body = Data(#"{"summary":{"balance":140},"rewards":[],"recentTransactions":[]}"#.utf8)
        case "/book/me/streak": body = DeployedEngagementBody.streak
        default: throw AppError.notFound
        }
        return try JSONCoding.decoder.decode(T.self, from: body)
    }
}

private func inMemoryContainer() throws -> ModelContainer {
    let schema = Schema([CachedKeyValue.self])
    return try ModelStoreOpener.open(
        for: schema,
        configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    )
}

@Suite("Engagement staleness (CL-111)")
struct EngagementStalenessTests {

    private struct Arm: Sendable, CustomTestStringConvertible {
        let name: String
        let read: @Sendable (EngagementRepository, Bool) async throws -> (Date, Bool)
        var testDescription: String { name }
    }

    private static let arms: [Arm] = [
        Arm(name: "tier") { repo, force in let r = try await repo.readTier(forceRefresh: force); return (r.fetchedAt, r.isFromCache) },
        Arm(name: "shop") { repo, force in let r = try await repo.readShop(forceRefresh: force); return (r.fetchedAt, r.isFromCache) },
        Arm(name: "badges") { repo, force in let r = try await repo.readBadges(forceRefresh: force); return (r.fetchedAt, r.isFromCache) },
        Arm(name: "flow-points") { repo, force in let r = try await repo.readFlowPoints(forceRefresh: force); return (r.fetchedAt, r.isFromCache) },
        Arm(name: "streak") { repo, force in let r = try await repo.readStreak(forceRefresh: force); return (r.fetchedAt, r.isFromCache) },
    ]

    @Test("the offline fallback carries the original fetchedAt and isFromCache, and never re-stamps it", arguments: arms)
    private func offlineFallbackCarriesOriginalFetchedAtAndIsFromCache(_ arm: Arm) async throws {
        let container = try inMemoryContainer()
        let client = SwitchableClient()

        // Online: the network answer is fresh.
        let online = EngagementRepository(apiClient: client, modelContainer: container)
        let (answeredAt, firstFromCache) = try await arm.read(online, true)
        #expect(!firstFromCache)

        try await Task.sleep(for: .milliseconds(20))
        client.isOnline = false

        // Offline, from the disk copy (a new repository, as after a relaunch):
        // served as cached, with the time the server answered.
        let relaunched = EngagementRepository(apiClient: client, modelContainer: container)
        let (diskAt, diskFromCache) = try await arm.read(relaunched, true)
        #expect(diskFromCache)
        #expect(abs(diskAt.timeIntervalSince(answeredAt)) < 0.001, "the disk copy must keep the server's time")

        // Offline, again, from memory: still the original time — the first
        // offline read did not re-stamp it as fresh...
        let (memoryAt, memoryFromCache) = try await arm.read(relaunched, false)
        #expect(memoryFromCache)
        #expect(abs(memoryAt.timeIntervalSince(answeredAt)) < 0.001)

        // ...and the same applies to the in-memory copy of the online repository.
        let (sameRepoAt, sameRepoFromCache) = try await arm.read(online, true)
        #expect(sameRepoFromCache)
        #expect(abs(sameRepoAt.timeIntervalSince(answeredAt)) < 0.001)
    }

    @Test("an offline fallback is not mistaken for fresh: the next read asks the network again")
    func offlineFallbackDoesNotSuppressTheNextRefresh() async throws {
        let container = try inMemoryContainer()
        let client = SwitchableClient()
        let seed = EngagementRepository(apiClient: client, modelContainer: container)
        _ = try await seed.readTier()
        // Age the disk copy past the tier TTL (5 min), as a relaunch hours later would see it.
        let context = ModelContext(container)
        for row in try context.fetch(FetchDescriptor<CachedKeyValue>()) {
            row.updatedAt = Date().addingTimeInterval(-3_600)
        }
        try context.save()

        client.isOnline = false
        let repo = EngagementRepository(apiClient: client, modelContainer: container)
        let offline = try await repo.readTier()
        #expect(offline.isFromCache)
        #expect(Date().timeIntervalSince(offline.fetchedAt) > 3_000)

        client.isOnline = true
        let before = client.requests
        let next = try await repo.readTier()
        #expect(client.requests == before + 1, "the hour-old fallback must not be served as within its TTL")
        #expect(!next.isFromCache)
    }

    @Test("a TTL cache hit is reported as cached, with the server's time")
    func ttlHitIsCached() async throws {
        let client = SwitchableClient()
        let repo = EngagementRepository(apiClient: client)
        let first = try await repo.readShop()
        let second = try await repo.readShop()
        #expect(!first.isFromCache)
        #expect(second.isFromCache)
        #expect(second.fetchedAt == first.fetchedAt)
        #expect(client.requests == 1)
    }

    @Test("the freshness note says 'as of' only for cached values, and says a refresh failed")
    func freshnessNoteText() {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(EngagementFreshnessNote.text(freshness: EngagementFreshness(fetchedAt: at, isFromCache: false), refreshFailed: false) == nil)
        #expect(EngagementFreshnessNote.text(freshness: EngagementFreshness(fetchedAt: at, isFromCache: true), refreshFailed: false)?.hasPrefix("As of ") == true)
        #expect(EngagementFreshnessNote.text(freshness: nil, refreshFailed: true) == "Couldn't refresh.")
    }

    @MainActor
    @Test("badges: a refresh that fails after a successful load is surfaced, not swallowed")
    func refreshFailureAfterLoadIsSurfaced() async {
        let client = SwitchableClient()
        let model = BadgesModel(repository: EngagementRepository(apiClient: client))
        await model.refresh()
        #expect(model.refreshFailure == nil)
        #expect(model.displayedBadges.first?.name == "First Chapter")
        client.serverDown = true
        await model.refresh()
        #expect(model.refreshFailure != nil, "the failed refresh used to be swallowed")
        #expect(model.displayedBadges.first?.name == "First Chapter", "the loaded list stays")
    }

    @MainActor
    @Test("badges: an offline refresh after load serves the cached list labelled as cached")
    func offlineRefreshIsLabelledCached() async {
        let client = SwitchableClient()
        let model = BadgesModel(repository: EngagementRepository(apiClient: client))
        await model.refresh()
        #expect(model.freshness?.isFromCache == false)
        client.isOnline = false
        await model.refresh()
        #expect(model.freshness?.isFromCache == true)
        #expect(model.refreshFailure == nil)
    }
}
