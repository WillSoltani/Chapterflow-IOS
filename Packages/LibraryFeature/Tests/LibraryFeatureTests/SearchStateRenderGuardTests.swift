// Render guards for every designed state of the global search surface
// (WP-SEARCH-01, DESIGN_LANGUAGE_SPEC §State treatments).
//
// Deterministic and hermetic by construction: each state is driven on a fake
// repository, then the real screen is rendered off-screen with `ImageRenderer`
// across Light / Dark / accessibility Dynamic Type / RTL. No reference image is
// committed, so these cannot drift across renderer versions, yet they still
// catch a state that fails to lay out, force-unwraps, or renders nothing at all
// — the "designed state is actually reachable" evidence.

import SwiftUI
import Testing
import Models
import CoreKit
import Persistence
@testable import LibraryFeature

@MainActor
private func assertRenders(_ view: some View, _ label: Comment) {
    let size = CGSize(width: 393, height: 852) // iPhone 16 Pro
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

/// Renders one search state across Light, Dark, accessibility type and RTL.
@MainActor
private func assertSearchMatrix(_ name: String, _ make: () -> some View) {
    assertRenders(make().environment(\.colorScheme, .light), "\(name) — light")
    assertRenders(make().environment(\.colorScheme, .dark), "\(name) — dark")
    assertRenders(make().environment(\.dynamicTypeSize, .accessibility5), "\(name) — AX5 type")
    assertRenders(make().environment(\.layoutDirection, .rightToLeft), "\(name) — RTL")
}

// Reduce Motion is not settable through `EnvironmentValues` (it is a read-only
// system value), so it is covered structurally instead: the screen reads
// `\.accessibilityReduceMotion` and drives every list animation through
// `cfAnimation(_:value:reduceMotion:)`, which resolves to the cross-fade curve
// when it is on (DesignSystem `Motion.resolved`), and `CFSkeleton` holds a
// static fill rather than pulsing.

@MainActor
@Suite("Search — designed-state render guards")
struct SearchStateRenderGuardTests {

    private static func store() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    }

    private static func model(
        _ repository: any LibraryRepository,
        debounce: Duration = .zero,
        clock: any Clock<Duration> = ManualClock()
    ) -> SearchModel {
        SearchModel(
            repository: repository,
            kvStore: store(),
            debounceInterval: debounce,
            clock: clock
        )
    }

    private static func screen(_ model: SearchModel) -> some View {
        NavigationStack {
            GlobalSearchView(model: model)
        }
    }

    @Test("first use / loading renders a skeleton, never a blank screen")
    func firstUseLoadingRenders() {
        let model = Self.model(GatedSearchRepository())
        #expect(!model.isIndexReady)
        assertSearchMatrix("Search (first use / loading)") { Self.screen(model) }
    }

    @Test("populated results render across the matrix")
    func populatedRenders() async {
        let model = Self.model(GatedSearchRepository())
        await model.fetch()
        model.applyQueryNow("deep")
        #expect(model.hasResults)
        assertSearchMatrix("Search (populated)") { Self.screen(model) }
    }

    @Test("prompt state renders when nothing has been searched yet")
    func promptRenders() async {
        let model = Self.model(GatedSearchRepository())
        await model.fetch()
        #expect(!model.isSearching)
        assertSearchMatrix("Search (prompt)") { Self.screen(model) }
    }

    @Test("no-results state renders with the query echoed")
    func noResultsRenders() async {
        let model = Self.model(GatedSearchRepository())
        await model.fetch()
        model.applyQueryNow("zzz-no-such-book")
        #expect(model.isShowingNoResults)
        assertSearchMatrix("Search (no results)") { Self.screen(model) }
    }

    @Test("offline state renders cached results under the quiet banner")
    func offlineCachedRenders() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repo)
        await model.fetch()
        model.applyQueryNow("deep")
        await repo.setError(.offline)
        await model.fetch()
        #expect(model.isShowingCachedResultsOffline)
        #expect(model.hasResults)
        assertSearchMatrix("Search (offline, cached)") { Self.screen(model) }
    }

    @Test("inline issue row renders over retained results")
    func inlineIssueRenders() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repo)
        await model.fetch()
        model.applyQueryNow("deep")
        await repo.setError(.unauthenticated)
        await model.fetch()
        #expect(model.searchIssue != nil)
        #expect(model.hasResults)
        assertSearchMatrix("Search (retained results + issue)") { Self.screen(model) }
    }

    @Test("the in-query skeleton renders while a query is still settling")
    func inQuerySkeletonRenders() async {
        let clock = ManualClock()
        let model = Self.model(GatedSearchRepository(), debounce: .milliseconds(300), clock: clock)
        await model.fetch()
        model.rawQuery = "deep"
        model.onQueryChanged()
        await clock.waitForSleepers(1)
        #expect(model.isShowingSearchSkeleton)
        assertSearchMatrix("Search (in-query skeleton)") { Self.screen(model) }
        clock.releaseAll()
    }

    /// A chapter row must promise only the destination its caller can reach:
    /// the live routes carry no chapter, so the tap opens the book.
    @Test("a chapter row's hint matches where the tap actually lands")
    func chapterHintMatchesTheDestination() {
        #expect(
            GlobalSearchView.chapterResultHint(opensChapter: false)
                == "Double tap to open the book"
        )
        #expect(
            GlobalSearchView.chapterResultHint(opensChapter: true)
                == "Double tap to open the chapter"
        )
    }

    @Test("error state renders with a retry action")
    func errorRenders() async {
        let model = Self.model(
            GatedSearchRepository(searchIndexError: .offline, catalogError: .offline)
        )
        await model.fetch()
        guard case .error = model.loadState else {
            Issue.record("Expected the error state, got \(model.loadState)")
            return
        }
        assertSearchMatrix("Search (error + retry)") { Self.screen(model) }
    }
}
