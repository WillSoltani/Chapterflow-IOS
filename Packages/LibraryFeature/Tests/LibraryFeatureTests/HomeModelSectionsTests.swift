import Testing
import Foundation
@testable import LibraryFeature
import EngagementFeature
import Fixtures
import Models
import Networking
import Persistence
import CoreKit

// MARK: - Today-first structure (CF-050 / WP-DS-02)

/// Screen-structure guard for the Today-first Home vision (CF-050). The next
/// meaningful action — "what to read / continue NOW" — must lead the screen.
/// Before this package these tests fail to build: `HomeModel.orderedSections`
/// and `HomeSection` did not exist and no test pinned the lead ordering, so a
/// reorder of the Home surface could regress the Today-first hierarchy silently
/// (the CF-053 root cause: top-screen structure was never asserted).
@Suite("HomeModel — Today-first structure")
@MainActor
struct HomeModelSectionsTests {

    @Test("continue-reading (Today) leads the screen when in-progress books exist")
    func todayLeadsWhenInProgress() async {
        let repo = FakeLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: Fixtures.savedBookIds
        )
        let model = HomeModel(repository: repo)
        await model.fetch()

        #expect(!model.continueReadingBooks.isEmpty)
        #expect(model.orderedSections.first == .today)
    }

    @Test("Today is omitted (not empty-leading) when no book is in progress")
    func todayOmittedWithoutProgress() async {
        let repo = FakeLibraryRepository(
            catalog: Fixtures.books,
            savedBookIds: Fixtures.savedBookIds
        )
        let model = HomeModel(repository: repo)
        await model.fetch()

        #expect(model.continueReadingBooks.isEmpty)
        #expect(!model.orderedSections.contains(.today))
        // The lead is still actionable — the first present section leads.
        #expect(model.orderedSections.first != nil)
    }

    // MARK: - CL-108: the Today lane (rebuilt deliberately)
    //
    // The section order now has a Today lane (due reviews, goal, streak) for a
    // signed-in reader whose shell injects its inputs. It leads; every OTHER
    // lane keeps the rule above: empty lanes never lead and never render.

    @Test("the Today lane leads a signed-in Home, then Continue Reading; empty lanes still never lead")
    func todayLaneLeadsAndEmptyLanesNeverLead() async {
        let repo = FakeLibraryRepository(catalog: Fixtures.books, savedBookIds: Fixtures.savedBookIds)
        let model = HomeModel(repository: repo, today: TodayLaneHarness().inputs())
        await model.fetch()

        #expect(model.orderedSections.first == .todayLane)
        // No book in progress: Continue Reading is absent, never an empty lead.
        #expect(!model.orderedSections.contains(.today))
        #expect(model.orderedSections.dropFirst().first != nil)
        #expect(!model.isContentEmpty)

        let reading = HomeModel(
            repository: FakeLibraryRepository(
                catalog: Fixtures.books, progress: Fixtures.progressOverview, savedBookIds: Fixtures.savedBookIds
            ),
            today: TodayLaneHarness().inputs()
        )
        await reading.fetch()
        #expect(Array(reading.orderedSections.prefix(2)) == [.todayLane, .today])
    }

    @Test("guests get no Today lane, whatever the shell injects")
    func guestsGetNoTodayLane() async {
        let model = HomeModel(
            repository: FakeLibraryRepository(catalog: Fixtures.books),
            isGuest: true,
            today: TodayLaneHarness().inputs()
        )
        await model.fetch()
        #expect(model.todayLane == nil)
        #expect(!model.orderedSections.contains(.todayLane))
        #expect(!model.orderedSections.isEmpty, "a guest Home still renders the catalog")
    }

    @Test("an empty library is still the designed empty state, with the Today lane drawn above it")
    func emptyLibraryKeepsDesignedEmptyStateWithTodayLane() async {
        let model = HomeModel(repository: FakeLibraryRepository(), today: TodayLaneHarness().inputs())
        await model.fetch()
        #expect(model.orderedSections == [.todayLane])
        #expect(model.isContentEmpty)
        #expect(model.todayLane != nil)
    }

    /// RED PROOF (base fcb766b, ~/cf-wt/_scratch/W2-SURFACES/red/CL-108.txt):
    /// Home's sections were Continue Reading, Your Library and Discover; no due
    /// review, goal or streak reached Home at all.
    @Test("the Today lane shows the server's due TOTAL, the goal and the streak, each part fault-isolated")
    func todayLaneShowsServerTotalDueGoalAndStreakEachFaultIsolated() async throws {
        // Every source answers: the due count is the stats TOTAL (5), never the
        // due page's length (2).
        let healthy = TodayLaneHarness()
        let home = HomeModel(repository: FakeLibraryRepository(catalog: Fixtures.books), today: healthy.inputs())
        await home.fetch()
        let lane = try #require(home.todayLane)
        await waitForToday(lane)
        #expect(lane.dueReviews == .known(5))
        #expect(lane.goal == .known(.init(minutes: 12, goalMinutes: 20)))
        #expect(lane.streakDays == .known(3))
        #expect(!healthy.client.requestedDuePage, "the lane read a due PAGE instead of the stats total")

        // One tap starts the review session.
        lane.startReview()
        #expect(healthy.reviewStarts == 1)

        // Each source failing alone leaves the other two parts and Home intact.
        for failing in TodayLaneHarness.Source.allCases {
            let harness = TodayLaneHarness(failing: failing)
            let model = HomeModel(repository: FakeLibraryRepository(catalog: Fixtures.books), today: harness.inputs())
            await model.fetch()
            let part = try #require(model.todayLane)
            await waitForToday(part)

            #expect(model.loadState == .loaded, "\(failing) blanked Home")
            #expect(model.orderedSections.contains(.discover), "\(failing) removed a library lane")
            #expect(model.orderedSections.first == .todayLane)
            typealias Lane = HomeTodayLaneModel
            let due: Lane.Part<Int> = failing == .reviewStats ? .unknown : .known(5)
            let goal: Lane.Part<Lane.Goal> = failing == .dashboard ? .unknown : .known(.init(minutes: 12, goalMinutes: 20))
            let streak: Lane.Part<Int> = failing == .streak ? .unknown : .known(3)
            #expect(part.dueReviews == due, "\(failing)")
            #expect(part.goal == goal, "\(failing)")
            #expect(part.streakDays == streak, "\(failing)")
        }
    }

    // `todayMinutesMs: nil` turns reading history off: the route then sends
    // `readingDays: []` it cannot vouch for (`me/dashboard/route.ts:124-140`).
    @Test("a goal the server could not measure (history off) is unknown, never 0")
    func unmeasuredGoalIsUnknownNotZero() async throws {
        let harness = TodayLaneHarness(todayMinutesMs: nil)
        let model = HomeModel(repository: FakeLibraryRepository(catalog: Fixtures.books), today: harness.inputs())
        await model.fetch()
        let lane = try #require(model.todayLane)
        await waitForToday(lane)
        #expect(lane.goal == .unknown)
    }

    private func waitForToday(_ lane: HomeTodayLaneModel) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let settled = lane.dueReviews != .loading && lane.goal != .loading && lane.streakDays != .loading
            if settled { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test("no actionable content reports empty for the designed empty state")
    func emptyWhenNothingActionable() async {
        let repo = FakeLibraryRepository()
        let model = HomeModel(repository: repo)
        await model.fetch()

        #expect(model.orderedSections.isEmpty)
        #expect(model.isContentEmpty)
    }

    // MARK: - Offline: cached content is retained, not replaced by an error wall

    @Test("an offline refresh keeps previously loaded content and flags offline")
    func offlineRetainsCachedContent() async {
        let repo = FakeLibraryRepository(
            catalog: Fixtures.books,
            progress: Fixtures.progressOverview,
            savedBookIds: Fixtures.savedBookIds
        )
        let model = HomeModel(repository: repo)
        await model.fetch()
        #expect(!model.books.isEmpty)

        // A subsequent offline failure must NOT wipe the cached catalog.
        await repo.setForcedError(.offline)
        await model.fetch()

        if case .error = model.loadState {
            Issue.record("offline refresh replaced cached content with an error wall")
        }
        #expect(!model.books.isEmpty)
        #expect(model.isShowingCachedContentOffline)
    }

    // MARK: - HOME-PERF (CL-137): grouping memoized per committed catalog

    @Test("grouping runs once per catalog commit however many times booksByCategory is read")
    func groupingIsMemoized() async {
        let repo = FakeLibraryRepository(catalog: Fixtures.books)
        let model = HomeModel(repository: repo)
        await model.fetch()
        #expect(model.categoryGroupingCount == 1)

        var covered = 0
        for _ in 0..<25 {
            covered = model.booksByCategory.reduce(0) { $0 + $1.books.count }
            _ = model.orderedSections
        }

        #expect(covered == Fixtures.books.count, "the memoized grouping still covers every book")
        #expect(model.categoryGroupingCount == 1, "reads must not regroup: \(model.categoryGroupingCount)")

        // A new committed catalog regroups exactly once more.
        await model.fetch()
        #expect(model.categoryGroupingCount == 2)
    }
}

// MARK: - Today lane harness (deployed shapes)

/// Serves the three sources the Today lane reads, in their deployed shapes:
/// - `GET /book/me/reviews?mode=stats` → `{stats:{totalCards,dueCards,…}}`
///   (`me/reviews/route.ts:28-31`, `_lib/fsrs-repo.ts:312-316` @ ef6f6a7ee);
///   `mode=due` → a PAGE whose `count` is its length (`route.ts:68-90`);
/// - `GET /book/me/dashboard` → the web aggregate with `readingDays` rows
///   (`me/dashboard/route.ts:131-148`, `_lib/book-metrics-repo.ts:133-159`);
/// - `GET /book/me/streak` → the flat streak body (`me/streak/route.ts:29-43`).
@MainActor
private final class TodayLaneHarness {
    enum Source: CaseIterable { case reviewStats, dashboard, streak }

    final class Client: APIClientProtocol, @unchecked Sendable {
        let failing: Source?
        let todayMinutesMs: Int?
        private let lock = NSLock()
        private var duePageRequested = false
        var requestedDuePage: Bool { lock.withLock { duePageRequested } }

        init(failing: Source?, todayMinutesMs: Int?) {
            self.failing = failing
            self.todayMinutesMs = todayMinutesMs
        }

        func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
            let body: String
            switch endpoint.path {
            case "/book/me/reviews":
                if endpoint.query.contains(where: { $0.name == "mode" && $0.value == "stats" }) {
                    guard failing != .reviewStats else { throw AppError.server(code: "internal", message: "boom", requestId: nil) }
                    body = #"{"stats":{"totalCards":12,"dueCards":5,"masteredCards":3,"averageStability":4.2,"streakDays":3}}"#
                } else {
                    lock.withLock { duePageRequested = true }
                    body = #"{"cards":[],"count":2,"items":[],"nextCursor":null,"hasMore":true}"#
                }
            case "/book/me/dashboard":
                guard failing != .dashboard else { throw AppError.offline }
                let rows = todayMinutesMs.map {
                    #"{"userId":"u-1","dayKey":"2026-09-26","totalActiveMs":\#($0),"updatedAt":"2026-09-26T14:02:00.000Z","lastActivityAt":"2026-09-26T14:02:00.000Z"}"#
                } ?? ""
                body = #"""
                {"catalog":[],"entitlement":{"plan":"FREE"},"profile":null,
                 "settings":{"privacy":{"saveReadingHistory":\#(todayMinutesMs != nil)}},
                 "progress":[],"bookStates":[],"chapterStates":[],"saved":[],
                 "readingDays":[\#(rows)],"badgeAwards":[],"insightPointsBalance":140,"partial":false,"warnings":[]}
                """#
            case "/book/me/streak":
                guard failing != .streak else { throw AppError.server(code: "internal", message: "boom", requestId: nil) }
                body = #"""
                {"currentStreak":3,"longestStreak":9,"lastActiveDate":"2026-09-26","shieldsHeld":1,"consistencyScore":40,
                 "nextMilestone":{"days":7,"ip":50,"daysRemaining":4},"milestonesReached":[3]}
                """#
            default:
                throw AppError.notFound
            }
            return try JSONCoding.decoder.decode(T.self, from: Data(body.utf8))
        }
    }

    let client: Client
    private(set) var reviewStarts = 0
    /// 2026-09-26 15:00Z on a UTC device: the server's day is the reader's day.
    private let clock = ReadingDayClock(now: { Date(timeIntervalSince1970: 1_790_434_800) }, deviceTimeZone: { .gmt })

    init(failing: Source? = nil, todayMinutesMs: Int? = 720_000) {
        client = Client(failing: failing, todayMinutesMs: todayMinutesMs)
    }

    func inputs() -> HomeTodayInputs {
        let repository = EngagementRepository(apiClient: client, modelContainer: nil, readingDayClock: clock)
        let store = DailyGoalStore(defaults: UserDefaults(suiteName: "HomeTodayLane.\(UUID().uuidString)") ?? .standard)
        store.dailyGoalMinutes = 20
        return HomeTodayInputs(
            engagementRepository: repository,
            dailyGoal: DailyGoalModel(repository: repository, store: store, readingDayClock: clock),
            streak: StreakModel(
                repository: repository,
                celebrationPresenter: CelebrationPresenter(),
                userDefaults: UserDefaults(suiteName: "HomeTodayLane.streak.\(UUID().uuidString)") ?? .standard
            ),
            onStartReview: { [weak self] in self?.reviewStarts += 1 }
        )
    }
}

// MARK: - HOME-PERF (CL-137): Discover rows are lazy children

/// Laziness itself cannot be observed from the package host (it renders no
/// scroll view), so this pins the view structure that provides it: Home's
/// Discover lane is a `LazyVStack` whose children are the category titles and
/// the individual card rows. Before CL-137 the lane was one `VStack` of every
/// card, which the outer lazy stack could only build whole.
@Suite("HomeView — Discover rows are lazy")
struct HomeViewLazyDiscoverStructureTests {

    private static func body(of declaration: String, in source: String) throws -> String {
        let start = try #require(source.range(of: declaration), "\(declaration) not found")
        let rest = source[start.upperBound...]
        let end = rest.range(of: "\n    }\n")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    @Test("the Discover lane is a LazyVStack of category titles and card rows, with no eager wrapper")
    func discoverLaneIsLazy() throws {
        let source = try CatalogProvenanceBannerTests.viewSource("HomeView.swift")
        let lane = try Self.body(of: "private var discoverSection: some View {", in: source)
        let lines = lane.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }

        #expect(lines.first { !$0.isEmpty } == "LazyVStack(alignment: .leading, spacing: 0) {", "\(lane)")
        #expect(!lane.contains("VStack(alignment: .leading, spacing: Space.xl)"), "the eager wrapper is back")
        #expect(lines.contains("ForEach(model.booksByCategory, id: \\.category) { group in"))
        #expect(lines.contains("ForEach(group.books) { book in"), "each card row is its own lazy child")
        #expect(lines.contains("discoverRow(book)"))
        #expect(!source.contains("func categorySection("), "a per-category eager block is back")
    }
}
