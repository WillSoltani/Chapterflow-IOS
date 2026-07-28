import Testing
import Foundation
import Models
import CoreKit
import Persistence
@testable import LibraryFeature

/// Cancellation, supersede and designed-state contract for global search
/// (WP-SEARCH-01 / CF2-029).
///
/// Every test here is deterministic: ordering comes from continuations
/// (``GatedSearchRepository``) and from logical time (``ManualClock``), never
/// from a wall-clock sleep, so the suite is safe under `swift test --parallel`.
@Suite("Search — cancellation & designed states")
@MainActor
struct SearchCancellationTests {

    private static func store() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    }

    // MARK: - Supersede

    @Test("a superseded index load cannot overwrite the newer one")
    func supersededIndexLoadCannotCommit() async {
        let repo = GatedSearchRepository(index: SearchFixtures.atomicOnlyIndex)
        let model = SearchModel(repository: repo, kvStore: Self.store(), debounceInterval: .zero)

        // Load #1 parks holding the OLD index.
        await repo.armHold()
        let stale = Task { await model.fetch() }
        await repo.waitForParks()

        // A newer load is issued against fresher data and must be honoured.
        await repo.setIndex(SearchFixtures.deepOnlyIndex)
        await model.fetch()

        // The older load now completes. It must not be able to publish.
        await repo.releaseAll()
        await stale.value

        model.applyQueryNow("deep")
        #expect(
            model.bookResults.map(\.book.bookId) == ["b-deep-work"],
            "the newer index must win; a superseded load must not publish its result"
        )
    }

    // MARK: - Transient failure

    @Test("a transient refresh failure keeps usable results on screen")
    func transientFailureKeepsResults() async {
        let repo = GatedSearchRepository()
        let model = SearchModel(repository: repo, kvStore: Self.store(), debounceInterval: .zero)
        await model.fetch()
        model.applyQueryNow("deep")
        #expect(model.bookResults.count == 1)

        await repo.setError(.offline)
        await model.fetch()

        #expect(
            model.bookResults.map(\.book.bookId) == ["b-deep-work"],
            "a transient refresh failure must not erase valid cached results"
        )
        if case .error(let message) = model.loadState {
            Issue.record(
                "offline refresh replaced usable cached results with an error wall: \(message)"
            )
        }
    }
}
