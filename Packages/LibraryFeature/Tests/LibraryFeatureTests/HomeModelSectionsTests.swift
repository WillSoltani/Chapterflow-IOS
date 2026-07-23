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
}
