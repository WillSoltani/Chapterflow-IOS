import Testing
@testable import LibraryFeature
import Fixtures
import Models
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
