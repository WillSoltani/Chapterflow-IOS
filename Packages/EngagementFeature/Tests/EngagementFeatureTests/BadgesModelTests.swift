import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// MARK: - Shared helpers

private final class Box<T: Sendable>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

private final class StubBadgesClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let data = try await handler(endpoint)
        do {
            return try JSONCoding.decoder.decode(T.self, from: data)
        } catch {
            throw AppError.decoding(error)
        }
    }
}

// MARK: - Badge fixtures

extension BadgeItem {
    static func fixture(
        id: String = "badge-1",
        name: String = "First Badge",
        category: String = "mastery",
        isEarned: Bool = true,
        earnedAt: String? = "2026-07-01T10:00:00Z"
    ) -> BadgeItem {
        BadgeItem(
            badgeId: id,
            name: name,
            description: "A test badge.",
            category: category,
            isEarned: isEarned,
            earnedAt: earnedAt,
            icon: "🏅"
        )
    }
}

private func makeBadgesRepo(_ badges: [BadgeItem]) -> EngagementRepository {
    let client = StubBadgesClient { endpoint in
        guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
        return try JSONCoding.encoder.encode(BadgesResponse(badges: badges))
    }
    return EngagementRepository(apiClient: client, modelContainer: nil)
}

private func makeOfflineRepo() -> EngagementRepository {
    let client = StubBadgesClient { _ in throw AppError.offline }
    return EngagementRepository(apiClient: client, modelContainer: nil)
}

// MARK: - EngagementRepository badge tests

@Suite("EngagementRepository — badges")
struct EngagementRepositoryBadgeTests {

    @Test("readBadges returns list from server")
    func fetchBadgesSuccess() async throws {
        let badges: [BadgeItem] = [.fixture(), .fixture(id: "badge-2", isEarned: false, earnedAt: nil)]
        let repo = makeBadgesRepo(badges)

        let result = try await repo.readBadges().value
        #expect(result.count == 2)
        #expect(result[0].badgeId == "badge-1")
    }

    @Test("readBadges caches within TTL")
    func fetchBadgesCachesResult() async throws {
        let callCount = Box(0)
        let client = StubBadgesClient { endpoint in
            guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
            callCount.value += 1
            return try JSONCoding.encoder.encode(BadgesResponse(badges: [.fixture()]))
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)

        _ = try await repo.readBadges().value
        _ = try await repo.readBadges().value
        #expect(callCount.value == 1, "Second call should use in-memory cache")
    }

    @Test("readBadges forceRefresh bypasses cache")
    func fetchBadgesForceRefresh() async throws {
        let callCount = Box(0)
        let client = StubBadgesClient { endpoint in
            guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
            callCount.value += 1
            return try JSONCoding.encoder.encode(BadgesResponse(badges: [.fixture()]))
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)

        _ = try await repo.readBadges().value
        _ = try await repo.readBadges(forceRefresh: true).value
        #expect(callCount.value == 2)
    }

    // V2-22: `currentBadges` had no production caller and was removed, with
    // its two tests that pinned only it. The cache it read is pinned by the
    // TTL and forceRefresh tests above and by the invalidation test below.

    @Test("invalidateAll clears badge cache")
    func invalidateAllClearsBadges() async throws {
        let callCount = Box(0)
        let client = StubBadgesClient { endpoint in
            guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
            callCount.value += 1
            return try JSONCoding.encoder.encode(BadgesResponse(badges: [.fixture()]))
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)
        _ = try await repo.readBadges().value
        await repo.invalidateAll()
        // The cached badges are gone: the next read asks the server again.
        _ = try await repo.readBadges().value
        #expect(callCount.value == 2, "invalidateAll must drop the cached badges")
    }

    @Test("offline with no cache propagates error")
    func offlineNoCacheThrows() async {
        let repo = makeOfflineRepo()
        do {
            _ = try await repo.readBadges().value
            Issue.record("Expected AppError.offline")
        } catch AppError.offline {
            // expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

// MARK: - BadgesModel initial state tests

@Suite("BadgesModel — initial state")
@MainActor
struct BadgesModelInitialStateTests {

    @Test("initial loadState is .loading")
    func initialState() {
        let model = BadgesModel(repository: makeBadgesRepo([]))
        if case .loading = model.loadState { } else {
            Issue.record("Expected .loading, got \(model.loadState)")
        }
    }

    @Test("displayedBadges is empty while loading")
    func displayedBadgesEmptyWhileLoading() {
        let model = BadgesModel(repository: makeBadgesRepo([]))
        #expect(model.displayedBadges.isEmpty)
    }

    @Test("selectedTrack defaults to nil")
    func selectedTrackDefaultsToNil() {
        let model = BadgesModel(repository: makeBadgesRepo([]))
        #expect(model.selectedTrack == nil)
    }
}

// MARK: - BadgesModel filtering tests

@Suite("BadgesModel — filtering")
@MainActor
struct BadgesModelFilteringTests {

    @Test("no filter returns all badges")
    func noFilterShowsAll() async {
        let badges: [BadgeItem] = [
            .fixture(id: "1", category: "mastery"),
            .fixture(id: "2", category: "consistency"),
            .fixture(id: "3", category: "exploration"),
        ]
        let model = BadgesModel(repository: makeBadgesRepo(badges))
        await model.refresh()
        #expect(model.displayedBadges.count == 3)
    }

    @Test("mastery filter returns only mastery badges")
    // swiftlint:disable:next inclusive_language
    func masteryFilter() async {
        let badges: [BadgeItem] = [
            .fixture(id: "1", category: "mastery"),
            .fixture(id: "2", category: "consistency"),
            .fixture(id: "3", category: "mastery"),
        ]
        let model = BadgesModel(repository: makeBadgesRepo(badges))
        await model.refresh()
        model.selectedTrack = .mastery
        let displayed = model.displayedBadges
        #expect(displayed.count == 2)
        #expect(displayed.allSatisfy { $0.category == "mastery" })
    }

    @Test("hidden filter returns only hidden badges")
    func hiddenFilter() async {
        let badges: [BadgeItem] = [
            .fixture(id: "1", category: "hidden"),
            .fixture(id: "2", category: "mastery"),
            .fixture(id: "3", category: "hidden", isEarned: false, earnedAt: nil),
        ]
        let model = BadgesModel(repository: makeBadgesRepo(badges))
        await model.refresh()
        model.selectedTrack = .hidden
        let displayed = model.displayedBadges
        #expect(displayed.count == 2)
        #expect(displayed.allSatisfy { $0.category == "hidden" })
    }

    @Test("exploration filter returns only exploration badges")
    func explorationFilter() async {
        let badges: [BadgeItem] = [
            .fixture(id: "1", category: "mastery"),
            .fixture(id: "2", category: "exploration"),
            .fixture(id: "3", category: "exploration"),
        ]
        let model = BadgesModel(repository: makeBadgesRepo(badges))
        await model.refresh()
        model.selectedTrack = .exploration
        #expect(model.displayedBadges.count == 2)
    }

    @Test("earned badges sort before locked")
    func earnedBeforeLocked() async {
        let badges: [BadgeItem] = [
            .fixture(id: "locked", isEarned: false, earnedAt: nil),
            .fixture(id: "earned", isEarned: true, earnedAt: "2026-07-01T00:00:00Z"),
        ]
        let model = BadgesModel(repository: makeBadgesRepo(badges))
        await model.refresh()
        #expect(model.displayedBadges.first?.badgeId == "earned")
    }

    /// The server sends no progress, so locked badges (cache-only) order by name,
    /// never by a progress number nobody measured.
    @Test("locked badges sort by name, not by an invented progress")
    func lockedSortByName() async {
        let badges: [BadgeItem] = [
            .fixture(id: "b", name: "Beta", isEarned: false, earnedAt: nil),
            .fixture(id: "a", name: "Alpha", isEarned: false, earnedAt: nil),
        ]
        let model = BadgesModel(repository: makeBadgesRepo(badges))
        await model.refresh()
        #expect(model.displayedBadges.filter { !$0.isEarned }.map(\.badgeId) == ["a", "b"])
    }

    @Test("unknown category badge appears in All but not in known tracks")
    func unknownCategoryInAllOnly() async {
        let badges: [BadgeItem] = [
            .fixture(id: "1", category: "mastery"),
            .fixture(id: "2", category: "social"), // unknown track
        ]
        let model = BadgesModel(repository: makeBadgesRepo(badges))
        await model.refresh()

        // All shows both
        #expect(model.displayedBadges.count == 2)

        // Mastery filter shows only mastery
        model.selectedTrack = .mastery
        #expect(model.displayedBadges.count == 1)

        // Consistency filter shows neither
        model.selectedTrack = .consistency
        #expect(model.displayedBadges.isEmpty)
    }
}

// MARK: - BadgesModel celebration tests

@Suite("BadgesModel — celebration")
@MainActor
struct BadgesModelCelebrationTests {

    @Test("newly earned badge after initial load triggers celebration")
    func newlyEarnedBadgeTriggersCelebration() async {
        let presenter = CelebrationPresenter()
        let returnUpdated = Box(false)
        let client = StubBadgesClient { endpoint in
            guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
            let badges: [BadgeItem] = returnUpdated.value
                ? [.fixture(id: "bg-1", isEarned: true, earnedAt: "2026-07-02T10:00:00Z")]
                : [.fixture(id: "bg-1", isEarned: false, earnedAt: nil)]
            return try JSONCoding.encoder.encode(BadgesResponse(badges: badges))
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)
        let model = BadgesModel(repository: repo, presenter: presenter)

        // First refresh: badge-1 not yet earned; seeds seenEarnedIds
        await model.refresh()
        #expect(!presenter.isPresenting, "No celebration on first load")

        // Badge earned on server; second refresh detects it
        returnUpdated.value = true
        await model.refresh()
        #expect(presenter.isPresenting, "Celebration should fire for newly earned badge")
        if case .badgeEarned(let b) = presenter.currentEvent {
            #expect(b.badgeId == "bg-1")
        } else {
            Issue.record("Expected .badgeEarned, got \(String(describing: presenter.currentEvent))")
        }
    }

    @Test("already-earned badge on first load does not trigger celebration")
    func existingEarnedBadgesNotCelebrated() async {
        let presenter = CelebrationPresenter()
        let badges: [BadgeItem] = [.fixture(id: "bg-1", isEarned: true, earnedAt: "2026-06-01T00:00:00Z")]
        let model = BadgesModel(repository: makeBadgesRepo(badges), presenter: presenter)

        await model.refresh()
        #expect(!presenter.isPresenting, "Pre-existing earned badge must not trigger celebration")
    }

    @Test("multiple newly earned badges all enqueued")
    func multipleNewlyEarnedEnqueued() async {
        let presenter = CelebrationPresenter()
        let returnUpdated = Box(false)
        let client = StubBadgesClient { endpoint in
            guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
            let badges: [BadgeItem] = returnUpdated.value
                ? [
                    .fixture(id: "bg-1", isEarned: true, earnedAt: "2026-07-02T10:00:00Z"),
                    .fixture(id: "bg-2", isEarned: true, earnedAt: "2026-07-02T10:01:00Z"),
                ]
                : [
                    .fixture(id: "bg-1", isEarned: false, earnedAt: nil),
                    .fixture(id: "bg-2", isEarned: false, earnedAt: nil),
                ]
            return try JSONCoding.encoder.encode(BadgesResponse(badges: badges))
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)
        let model = BadgesModel(repository: repo, presenter: presenter)

        await model.refresh()
        returnUpdated.value = true
        await model.refresh()

        #expect(presenter.isPresenting)
        // Advance past first event
        presenter.advance()
        #expect(presenter.isPresenting, "Second badge celebration should be queued")
    }

    @Test("no presenter — celebration silently skipped, no crash")
    func noPresenterNocrash() async {
        let shouldBeEarned = Box(false)
        let client = StubBadgesClient { endpoint in
            guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
            let badge = BadgeItem.fixture(
                id: "bg-x",
                isEarned: shouldBeEarned.value,
                earnedAt: shouldBeEarned.value ? "2026-07-02T10:00:00Z" : nil
            )
            return try JSONCoding.encoder.encode(BadgesResponse(badges: [badge]))
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)
        let model = BadgesModel(repository: repo, presenter: nil)

        // First fetch: badge locked — seeds seenEarnedIds with {}
        await model.refresh()
        #expect(!model.displayedBadges.isEmpty)

        // Badge becomes earned — detectAndCelebrate calls guard let presenter → returns early, no crash
        shouldBeEarned.value = true
        await model.refresh()

        if case .loaded(let badges) = model.loadState {
            #expect(badges.first?.isEarned == true)
        } else {
            Issue.record("Expected loaded state after second refresh")
        }
    }
}

// MARK: - AchievementTrack tests

@Suite("AchievementTrack")
struct AchievementTrackTests {

    @Test("from(category:) maps known values correctly")
    func knownCategoryMapping() {
        #expect(AchievementTrack.from(category: "mastery") == .mastery)
        #expect(AchievementTrack.from(category: "consistency") == .consistency)
        #expect(AchievementTrack.from(category: "exploration") == .exploration)
        #expect(AchievementTrack.from(category: "hidden") == .hidden)
    }

    @Test("from(category:) is case-insensitive")
    func caseInsensitiveMapping() {
        #expect(AchievementTrack.from(category: "MASTERY") == .mastery)
        #expect(AchievementTrack.from(category: "Consistency") == .consistency)
    }

    @Test("from(category:) returns nil for unknown categories")
    func unknownCategoryReturnsNil() {
        #expect(AchievementTrack.from(category: "social") == nil)
        #expect(AchievementTrack.from(category: "") == nil)
        #expect(AchievementTrack.from(category: "future_track") == nil)
    }

    @Test("all tracks have non-empty displayName and systemImage")
    func allTracksHaveDisplayInfo() {
        for track in AchievementTrack.allCases {
            #expect(!track.displayName.isEmpty)
            #expect(!track.systemImage.isEmpty)
        }
    }

    @Test("four known cases exist")
    func caseCount() {
        #expect(AchievementTrack.allCases.count == 4)
    }
}

// MARK: - Badge naming (CR1-contract-decode-exhaustive-19)

/// `GET /book/me/badges` — `me/badges/route.ts:29-36`, rows from
/// `_lib/book-metrics-repo.ts:161-187`: earned awards only, no names.
private let deployedAwardsBody = Data(#"""
{"awards":[{"userId":"u-1","badgeId":"first-chapter","earnedAt":"2026-09-20T10:00:00.000Z","updatedAt":"2026-09-20T10:00:00.000Z","tier":"Bronze"},
           {"userId":"u-1","badgeId":"journey-habits","earnedAt":"2026-09-21T10:00:00.000Z","updatedAt":"2026-09-21T10:00:00.000Z","tier":"gold"}]}
"""#.utf8)

@Suite("Badge naming — catalog, definition, generic; never the raw id")
@MainActor
struct BadgeNamingTests {

    @Test("an earned award is named from the backend catalog, an unknown id generically, never by its raw id")
    func earnedAwardIsNamedFromCatalogNeverRawId() async throws {
        let client = StubBadgesClient { endpoint in
            guard endpoint.path == "/book/me/badges" else { throw AppError.notFound }
            return deployedAwardsBody
        }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)
        let badges = try await repo.readBadges().value
        let known = try #require(badges.first { $0.badgeId == "first-chapter" })
        #expect(known.name == "First Chapter")
        #expect(known.category == "Getting Started")
        #expect(known.isEarned)
        // A journey award the catalog does not know reads as a journey badge,
        // never "Achievement" and never its raw id (V2-09).
        let journey = try #require(badges.first { $0.badgeId == "journey-habits" })
        #expect(journey.name == "Journey badge")
        #expect(badges.allSatisfy { $0.name != $0.badgeId })

        // The screen model sees the same names.
        let model = BadgesModel(repository: repo)
        await model.refresh()
        #expect(model.displayedBadges.map(\.name).sorted() == ["Journey badge", "First Chapter"].sorted())
    }

    // V2-07: the `definitionNames` parameter had no production caller and was
    // removed; a badge is named by the catalog, then by the name its body carried.
    @Test("a journey or event badge is named by the name its body carried")
    func definitionNamesItsBadge() {
        let award = BadgeItem(badgeId: "journey-habits", name: "Habit Builder", description: "",
                              category: "achievement", isEarned: true, earnedAt: nil, icon: nil)
        #expect(BadgeCatalog.named(award).name == "Habit Builder")
        // A cached row written by an older build that named the badge by its id is renamed.
        let legacy = BadgeItem(badgeId: "mystery", name: "mystery", description: "",
                               category: "achievement", isEarned: true, earnedAt: nil, icon: nil)
        #expect(BadgeCatalog.named(legacy).name == BadgeItem.genericName)
    }

    /// V2-09. `GET /me/badges` returns every award, journey and event awards
    /// included (`me/badges/route.ts:29-35`, `journey-repo.ts:218-225`), but
    /// only `{badgeId, earnedAt, tier?}`, and no production read loads the
    /// journey or event definitions that would name them. So a badge the catalog
    /// does not know is labelled by its class: the backend content ids carry a
    /// `journey-` (`content/journeys/journeys.json`, e.g. `journey-habit-builder`)
    /// or `event-` (`content/events/events.json`, e.g. `event-spring-clarity-2026`)
    /// prefix. Any other unnamed badge gets the generic label. Never the raw id,
    /// and never a specific name the app has not been given.
    @Test("an unnamed journey or event badge carries its class label; any other unnamed badge the generic one")
    func unnamedBadgesCarryALocalizedClassLabel() {
        func award(_ id: String, name: String = BadgeItem.genericName) -> BadgeItem {
            BadgeItem(badgeId: id, name: name, description: "", category: "achievement",
                      isEarned: true, earnedAt: nil, icon: nil)
        }
        let journey = BadgeCatalog.named(award("journey-habit-builder"))
        let event = BadgeCatalog.named(award("event-spring-clarity-2026"))
        let other = BadgeCatalog.named(award("mystery-award"))
        #expect(journey.name == "Journey badge")
        #expect(event.name == "Event badge")
        #expect(other.name == "Achievement")
        // Old cached rows that carried the raw id as their name get the same labels.
        #expect(BadgeCatalog.named(award("journey-x", name: "journey-x")).name == "Journey badge")
        #expect(BadgeCatalog.named(award("event-y", name: "event-y")).name == "Event badge")
        // Only the content prefix counts: a bare word or an id that merely
        // contains it is not a journey or event badge.
        #expect(BadgeCatalog.named(award("journey")).name == "Achievement")
        #expect(BadgeCatalog.named(award("my-journey-badge")).name == "Achievement")
        // A name the app was given still wins over the class label, and the
        // catalog still wins over everything.
        #expect(BadgeCatalog.named(award("journey-habit-builder", name: "Habit Builder")).name == "Habit Builder")
        #expect(BadgeCatalog.named(award("event-z", name: "Spring Clarity")).name == "Spring Clarity")
        #expect(BadgeCatalog.named(award("first-chapter")).name == "First Chapter")
        for badge in [journey, event, other] {
            #expect(badge.name != badge.badgeId)
        }
    }

    @Test("a badges body with no awards key is a failure through the repository, not an empty list")
    func badgesBodyWithoutAwardsIsFailureNotEmpty() async {
        let client = StubBadgesClient { _ in Data(#"{"ok":true}"#.utf8) }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)
        await #expect(throws: AppError.self) { _ = try await repo.readBadges().value }
        let model = BadgesModel(repository: repo)
        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }
        guard case .error = model.loadState else {
            Issue.record("a body with no awards must not load as an empty badge list, got \(model.loadState)")
            return
        }
    }

    /// Generated from `lib/badges/badge-ui-definitions.ts` @ ef6f6a7ee (56 definitions).
    @Test("the generated catalog carries all 56 backend definitions with unique ids")
    func catalogCarriesEveryDefinition() {
        #expect(BadgeCatalog.entries.count == 56)
        #expect(Set(BadgeCatalog.entries.map(\.id)).count == 56)
        #expect(BadgeCatalog.entries.allSatisfy { !$0.name.isEmpty && $0.name != $0.id })
        #expect(BadgeCatalog.systemImage(for: "first-chapter") == "book.fill")
        #expect(BadgeCatalog.systemImage(for: "not-in-catalog") == nil)
    }

    @Test("progress and target keys are ignored: a badge carries no numbers the server never sends")
    func progressKeysAreIgnored() throws {
        let json = Data(#"{"badgeId":"b1","name":"Test","description":"d","category":"mastery","isEarned":false,"earnedAt":null,"icon":null,"progress":7,"target":10}"#.utf8)
        let badge = try JSONCoding.decoder.decode(BadgeItem.self, from: json)
        let encoded = try #require(String(data: try JSONCoding.encoder.encode(badge), encoding: .utf8))
        #expect(!encoded.contains("progress"))
        #expect(!encoded.contains("target"))
    }
}

// MARK: - BadgesResponse evolution (tolerant decoding)

@Suite("BadgesResponse lossy decoding (evolution)")
struct BadgesResponseEvolutionTests {

    @Test("null element is dropped; rest survive")
    func nullBadgeDropped() throws {
        let good = #"{"badgeId":"b1","name":"N","description":"d","category":"mastery","isEarned":false,"earnedAt":null,"icon":null}"#
        let json = "{\"badges\":[\(good),null,\(good)]}".data(using: .utf8)!
        let resp = try JSONCoding.decoder.decode(BadgesResponse.self, from: json)
        #expect(resp.badges.count == 2)
    }

    @Test("element missing the identity field is dropped; rest survive")
    func missingIdentityDropped() throws {
        // Post-reconciliation, `badgeId` is the ONLY required field — the
        // deployed /me/badges returns bare award records ({badgeId, earnedAt})
        // whose display fields default rather than dropping the badge.
        let good = #"{"badgeId":"b1","name":"N","description":"d","category":"mastery","isEarned":false,"earnedAt":null,"icon":null}"#
        let bad = #"{"name":"No identity"}"#
        let json = "{\"badges\":[\(good),\(bad),\(good)]}".data(using: .utf8)!
        let resp = try JSONCoding.decoder.decode(BadgesResponse.self, from: json)
        #expect(resp.badges.count == 2)
        #expect(resp.badges.allSatisfy { $0.badgeId == "b1" })
    }

    @Test("deployed award record decodes with inferred isEarned + defaulted display fields")
    func deployedAwardRecordDecodes() throws {
        let award = #"{"badgeId":"first-book","earnedAt":"2026-07-01T00:00:00Z","tier":"bronze"}"#
        let json = "{\"awards\":[\(award)]}".data(using: .utf8)!
        let resp = try JSONCoding.decoder.decode(BadgesResponse.self, from: json)
        #expect(resp.badges.count == 1)
        let badge = try #require(resp.badges.first)
        #expect(badge.badgeId == "first-book")
        #expect(badge.isEarned) // inferred from earnedAt
        #expect(badge.name == BadgeItem.genericName) // never the raw id (CR1-19)
    }

    @Test("extra future fields are silently ignored")
    func extraFieldsIgnored() throws {
        let withExtra = #"{"badgeId":"b1","name":"N","description":"d","category":"mastery","isEarned":true,"earnedAt":"2024-01-01T00:00:00Z","icon":"🏅","futureField":"val","newMetric":42}"#
        let json = "{\"badges\":[\(withExtra)]}".data(using: .utf8)!
        let resp = try JSONCoding.decoder.decode(BadgesResponse.self, from: json)
        #expect(resp.badges.count == 1)
        #expect(resp.badges[0].badgeId == "b1")
    }
}
