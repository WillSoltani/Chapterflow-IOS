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

// MARK: - The session-owned applied-learning surfaces (invariants 15 and 19)

// Journeys, the Seasonal Event, Commitments and Scenarios are built once per
// session scope (W2-SURFACES), so:
//  - a failed first load must not stick: the next `load()` ("Try Again", or
//    reopening the screen, or Profile asking again) reads the server again;
//  - a cached value carries `fetchedAt`/`isFromCache`, and a pull-to-refresh
//    that fails after a successful load is surfaced, not swallowed.
// Fed as real HTTP status + body through the production `APIClient`
// (`ApplyRouteStub`, in ApplySurfaceHTTPTests.swift). Route evidence there.

private enum AppliedWire {
    static let journeysPath = "GET /book/books/journeys"
    static let eventPath = "GET /book/events/active"
    static let commitmentsPath = "GET /book/me/commitments"
    static let scenariosPath = "GET /book/me/books/b1/chapters/2/scenarios"
    static let journeyPath = "GET /book/me/journeys/j-1"

    /// The catalog in the client's own encoding of `JourneysListResponse` (the
    /// same encoding its disk cache round-trips); these tests pin behaviour,
    /// the catalog's deployed decode is pinned in Models' DeployedApplyShapeTests.
    static func catalog() throws -> String {
        String(bytes: try JSONCoding.encoder.encode(JourneysListResponse(journeys: [catalogItem()])), encoding: .utf8) ?? ""
    }

    static func catalogItem() -> JourneyCatalogItem {
        JourneyCatalogItem(
            journeyId: "j-1", title: "Habits", description: "d", durationWeeks: 4,
            books: [JourneyBookEntry(bookId: "b1", title: nil, author: nil, cover: nil, reason: "Start.", order: 1)],
            completionBadge: nil, bonusFlowPoints: 300, gradient: nil
        )
    }

    /// `GET /book/me/journeys/{id}` without `progress` (not started), `me/journeys/[journeyId]/route.ts:15-61`.
    static let journeyDetail = #"""
    {"journey":{"journeyId":"j-1","title":"Habits","description":"d","category":"c","difficulty":"d","estimatedWeeks":4,
     "books":[{"bookId":"b1","order":1,"reason":"Start.","title":"Atomic Habits","author":"James Clear","coverImage":null,"category":"c","completed":false}],
     "badge":{"badgeId":"jb","name":"Habit Architect","icon":"repeat"},"bonusIP":300,"coverGradient":["#111111","#222222"]}}
    """#

    /// `GET /book/events/active`, `events/active/route.ts:16-43` (not joined).
    static let activeEvent = #"""
    {"events":[{"eventId":"autumn","title":"Autumn Sprint","description":"Ten chapters.","startDate":"2026-09-15T00:00:00.000Z",
     "endDate":"2099-10-15T00:00:00.000Z","books":["b1"],"dailyChapterTarget":2,"targetChapters":10,
     "badge":{"badgeId":"event-autumn","name":"Autumn Reader","icon":"leaf"},"bonusIP":200}]}
    """#

    /// `GET /book/me/commitments`, `me/commitments/route.ts:21-29`.
    static let commitments = #"""
    {"commitments":[{"userId":"u-1","commitmentId":"c-1","bookId":"b1","chapterNumber":2,"ifThenPlan":"If I pour coffee, then I read one page.",
     "commitDate":"2026-09-20T08:00:00.000Z","followUpDate":"2099-09-23T08:00:00.000Z","followUpDays":3,"status":"active",
     "followThroughReflection":null,"followThroughSubmittedAt":null,"ipAwarded":0,"notificationSentAt":null,
     "createdAt":"2026-09-20T08:00:00.000Z","updatedAt":"2026-09-20T08:00:00.000Z"}]}
    """#

    /// `GET .../chapters/{n}/scenarios`, `scenarios/route.ts:148-190`.
    static let scenarios = #"""
    {"approvedScenarios":[],"mySubmissions":[{"submissionId":"s-9","title":"Coffee page",
     "scenario":"Maya pours coffee every morning and reads one page.","whatToDo":"Read a page while the coffee brews.",
     "whyItMatters":"It anchors a new habit to an old one.","scope":"personal","status":"pending",
     "createdAt":"2026-09-26T12:00:00.000Z","reviewedAt":null,"reviewNotes":null}],"points":140}
    """#

    static let serverError = StubAnswer.error(500, "server_error", "boom")
}

@Suite("Applied-learning surfaces — retry and freshness")
@MainActor
struct AppliedSurfaceFreshnessTests {

    private static func isError<T>(_ state: T) -> Bool {
        String(describing: state).hasPrefix("error(")
    }

    // MARK: A failed load does not stick (a session-owned model)

    @Test("journeys: load() after a failed load reads the server again and lands loaded")
    func journeysLoadRetriesAfterAFailedLoad() async throws {
        let (client, host) = ApplyRouteStub.client([AppliedWire.journeysPath: [.offline]])
        let model = JourneysModel(repository: JourneysRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
        model.load()
        await waitUntil { Self.isError(model.loadState) }
        #expect(Self.isError(model.loadState))

        ApplyRouteStub.set(AppliedWire.journeysPath, [.json(200, try AppliedWire.catalog())], host: host)
        model.load() // "Try Again", or reopening the list or a journeys/<id> link
        await waitUntil { model.journey(id: "j-1") != nil }
        #expect(model.journey(id: "j-1") != nil, "the failed load stuck: load() was a no-op from .error")
        #expect(ApplyRouteStub.requests(host: host).filter { $0.method == "GET" }.count == 2)
    }

    @Test("journey detail: load() after a failed load reads the server again")
    func journeyDetailLoadRetriesAfterAFailedLoad() async {
        let (client, host) = ApplyRouteStub.client([AppliedWire.journeyPath: [.offline]])
        let model = JourneyDetailModel(
            journey: AppliedWire.catalogItem(), repository: JourneysRepository(apiClient: client),
            celebrationPresenter: CelebrationPresenter()
        )
        model.load()
        await waitUntil { Self.isError(model.loadState) }
        #expect(Self.isError(model.loadState))

        ApplyRouteStub.set(AppliedWire.journeyPath, [.json(200, AppliedWire.journeyDetail)], host: host)
        model.load()
        await waitUntil { if case .loaded = model.loadState { return true } else { return false } }
        if case .loaded = model.loadState { } else { Issue.record("the failed load stuck, got \(model.loadState)") }
    }

    @Test("seasonal event: Try Again after a failed check reads the server again and shows the event")
    func seasonalEventLoadRetriesAfterAFailedLoad() async {
        let (client, host) = ApplyRouteStub.client([AppliedWire.eventPath: [.offline]])
        let model = SeasonalEventModel(repository: SeasonalEventRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
        model.load()
        await waitUntil { Self.isError(model.loadState) }
        #expect(model.activeEvent == nil)
        #expect(!model.isKnownToHaveNoActiveEvent, "a failed check is unknown, not 'no event'")

        ApplyRouteStub.set(AppliedWire.eventPath, [.json(200, AppliedWire.activeEvent)], host: host)
        model.load() // the error view's "Try Again", and Profile asking again
        await waitUntil { model.activeEvent != nil }
        #expect(model.activeEvent?.eventId == "autumn", "the failed check stuck: load() was a no-op from .error")
    }

    @Test("load() while a load is in flight does not start a second one")
    func loadIsSingleFlight() async throws {
        let (client, host) = ApplyRouteStub.client([AppliedWire.journeysPath: [.json(200, try AppliedWire.catalog())]])
        let model = JourneysModel(repository: JourneysRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
        model.load()
        model.load()
        await waitUntil { model.journey(id: "j-1") != nil }
        model.load() // loaded: no-op
        #expect(ApplyRouteStub.requests(host: host).count == 1)
    }

    // MARK: A failed pull-to-refresh after a load is surfaced

    @Test("journeys: a refresh that fails after a load is surfaced; the list stays")
    func journeysRefreshFailureAfterLoadIsSurfaced() async throws {
        let (client, host) = ApplyRouteStub.client([AppliedWire.journeysPath: [.json(200, try AppliedWire.catalog())]])
        let model = JourneysModel(repository: JourneysRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
        await model.refresh()
        #expect(model.freshness?.isFromCache == false)
        #expect(model.refreshFailure == nil)
        ApplyRouteStub.set(AppliedWire.journeysPath, [AppliedWire.serverError], host: host)
        await model.refresh()
        #expect(model.refreshFailure != nil, "the failed refresh was swallowed")
        #expect(model.journey(id: "j-1") != nil, "the loaded list stays")
    }

    @Test("journey detail: a refresh that fails after a load is surfaced")
    func journeyDetailRefreshFailureAfterLoadIsSurfaced() async {
        let (client, host) = ApplyRouteStub.client([AppliedWire.journeyPath: [.json(200, AppliedWire.journeyDetail)]])
        let model = JourneyDetailModel(
            journey: AppliedWire.catalogItem(), repository: JourneysRepository(apiClient: client),
            celebrationPresenter: CelebrationPresenter()
        )
        await model.refresh()
        #expect(model.refreshFailure == nil)
        #expect(model.freshness?.isFromCache == false)
        ApplyRouteStub.set(AppliedWire.journeyPath, [AppliedWire.serverError], host: host)
        await model.refresh()
        #expect(model.refreshFailure != nil, "the failed refresh was swallowed")
        if case .loaded = model.loadState { } else { Issue.record("the loaded journey must stay") }
    }

    @Test("seasonal event: a refresh that fails after a load is surfaced; the event stays")
    func seasonalEventRefreshFailureAfterLoadIsSurfaced() async {
        let (client, host) = ApplyRouteStub.client([AppliedWire.eventPath: [.json(200, AppliedWire.activeEvent)]])
        let model = SeasonalEventModel(repository: SeasonalEventRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
        await model.refresh()
        #expect(model.freshness?.isFromCache == false)
        #expect(model.refreshFailure == nil)
        ApplyRouteStub.set(AppliedWire.eventPath, [AppliedWire.serverError], host: host)
        await model.refresh()
        #expect(model.refreshFailure != nil, "the failed refresh was swallowed")
        #expect(model.activeEvent?.eventId == "autumn")
    }

    @Test("commitments: a refresh that fails after a load is surfaced; an offline one is labelled cached")
    func commitmentsRefreshFailureAfterLoadIsSurfaced() async {
        let (client, host) = ApplyRouteStub.client([AppliedWire.commitmentsPath: [.json(200, AppliedWire.commitments)]])
        let model = CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        await model.refresh()
        #expect(model.freshness?.isFromCache == false)
        let answeredAt = model.freshness?.fetchedAt
        ApplyRouteStub.set(AppliedWire.commitmentsPath, [AppliedWire.serverError], host: host)
        await model.refresh()
        #expect(model.refreshFailure != nil, "the failed refresh was swallowed")
        guard case .loaded(let kept) = model.loadState else {
            Issue.record("the loaded list was replaced by \(model.loadState)")
            return
        }
        #expect(kept.contains { $0.id == "c-1" }, "the loaded list stays")

        ApplyRouteStub.set(AppliedWire.commitmentsPath, [.offline], host: host)
        await model.refresh()
        #expect(model.freshness?.isFromCache == true, "the offline fallback must say it is cached")
        #expect(model.freshness?.fetchedAt == answeredAt, "the offline fallback must keep the server's time")
        #expect(model.refreshFailure == nil)
    }

    @Test("scenarios: a refresh that fails after a load is surfaced; an offline one is labelled cached")
    func scenariosRefreshFailureAfterLoadIsSurfaced() async {
        let (client, host) = ApplyRouteStub.client([AppliedWire.scenariosPath: [.json(200, AppliedWire.scenarios)]])
        let model = ScenariosModel(repository: ScenarioRepository(apiClient: client), bookId: "b1", chapterNumber: 2)
        await model.refresh()
        #expect(model.freshness?.isFromCache == false)
        let answeredAt = model.freshness?.fetchedAt
        ApplyRouteStub.set(AppliedWire.scenariosPath, [AppliedWire.serverError], host: host)
        await model.refresh()
        #expect(model.refreshFailure != nil, "the failed refresh was swallowed")
        #expect(model.myScenarios.map(\.id) == ["s-9"], "the loaded list stays")

        ApplyRouteStub.set(AppliedWire.scenariosPath, [.offline], host: host)
        await model.refresh()
        #expect(model.freshness?.isFromCache == true, "the offline fallback must say it is cached")
        #expect(model.freshness?.fetchedAt == answeredAt, "the offline fallback must keep the server's time")
        #expect(model.refreshFailure == nil)
    }

    // MARK: Cached reads carry fetchedAt and isFromCache

    @Test("journeys: a TTL hit and the offline disk copy are cached, with the server's time")
    func journeysCachedReadsCarryFreshness() async throws {
        let container = try inMemoryContainer()
        let (client, host) = ApplyRouteStub.client([AppliedWire.journeysPath: [.json(200, try AppliedWire.catalog())]])
        let repo = JourneysRepository(apiClient: client, modelContainer: container)
        let first = try await repo.fetchJourneys()
        #expect(!first.isFromCache)
        let hit = try await repo.fetchJourneys()
        #expect(hit.isFromCache)
        #expect(hit.fetchedAt == first.fetchedAt)

        try await Task.sleep(for: .milliseconds(20))
        ApplyRouteStub.set(AppliedWire.journeysPath, [.offline], host: host)
        let relaunched = JourneysRepository(apiClient: client, modelContainer: container)
        let disk = try await relaunched.fetchJourneys()
        #expect(disk.isFromCache)
        #expect(abs(disk.fetchedAt.timeIntervalSince(first.fetchedAt)) < 0.001, "the disk copy must keep the server's time")
        #expect(disk.value.map(\.journeyId) == ["j-1"])
    }

    @Test("journey detail, event and progress: a TTL hit is cached with the server's time")
    func detailEventAndProgressCachedReadsCarryFreshness() async throws {
        let (client, _) = ApplyRouteStub.client([
            AppliedWire.journeyPath: [.json(200, AppliedWire.journeyDetail)],
            AppliedWire.eventPath: [.json(200, AppliedWire.activeEvent)],
        ])
        let journeys = JourneysRepository(apiClient: client)
        let detail = try await journeys.fetchUserJourney(id: "j-1")
        let detailHit = try await journeys.fetchUserJourney(id: "j-1")
        #expect(!detail.isFromCache && detailHit.isFromCache && detailHit.fetchedAt == detail.fetchedAt)

        let events = SeasonalEventRepository(apiClient: client)
        let event = try await events.fetchActiveEvent()
        let eventHit = try await events.fetchActiveEvent()
        #expect(!event.isFromCache && eventHit.isFromCache && eventHit.fetchedAt == event.fetchedAt)
        // The feed seeded the participation cache (here: not joined), at the feed's time.
        let progress = try await events.fetchEventProgress(eventId: "autumn")
        #expect(progress.isFromCache && progress.fetchedAt == event.fetchedAt)
    }
}
