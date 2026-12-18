// Approved-reference render guards for the WP-DS-02 editorial surfaces.
//
// SNAPSHOT LANE STATUS: pixel-diff snapshots are BLOCKED pending WP-SNAPSHOT-01
// (no committed on-device reference harness exists for these material-heavy
// surfaces — ContentUnavailableView, `.regularMaterial`, system materials whose
// pixels drift across OS point releases; committing reference PNGs would flake,
// per the LibraryRenderGuardTests rationale). Until that harness lands these are
// DETERMINISTIC, HERMETIC render guards: each named state renders off-screen via
// `ImageRenderer` across the light+dark × default+AX3 Dynamic Type matrix the
// package brief names, asserting a non-empty bitmap — catching layout traps,
// force-unwrap crashes and infinite-layout bugs without a drift-prone reference.
// The states covered ARE the approved design states (Discover populated / empty /
// loading, Book Detail populated / error); an owner reviews them post-hoc.

import SwiftUI
import Testing
import Persistence
@testable import LibraryFeature

@MainActor
private func assertRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize = CGSize(width: 393, height: 852)
) {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

/// Renders one screen across light+dark × default+AX3 (the brief's snapshot pairs).
@MainActor
private func assertPairs<V: View>(_ name: String, _ make: () -> V) {
    assertRenders(make().environment(\.colorScheme, .light), "\(name) — light · default")
    assertRenders(make().environment(\.colorScheme, .dark), "\(name) — dark · default")
    assertRenders(
        make().environment(\.colorScheme, .light).environment(\.dynamicTypeSize, .accessibility3),
        "\(name) — light · AX3"
    )
    assertRenders(
        make().environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .accessibility3),
        "\(name) — dark · AX3"
    )
}

@MainActor
@Suite("Editorial surfaces — approved render guards (WP-DS-02)")
struct EditorialSurfaceSnapshotTests {

    // MARK: - Discover

    @Test("Discover — populated (editorial shelves)")
    func discoverPopulated() async {
        let model = DiscoverModel(repository: PreviewData.loadedRepo, userInterests: ["Productivity"])
        await model.fetch()
        assertPairs("Discover · populated") {
            DiscoverView(model: model, bookDetailRepository: PreviewData.bookDetailInProgress)
        }
    }

    @Test("Discover — empty (designed empty state)")
    func discoverEmpty() async {
        let model = DiscoverModel(repository: PreviewData.emptyRepo)
        await model.fetch()
        assertPairs("Discover · empty") {
            DiscoverView(model: model, bookDetailRepository: PreviewData.bookDetailFreeLocked)
        }
    }

    @Test("Discover — loading (skeleton mirrors final layout)")
    func discoverLoading() {
        // A fresh view is `.idle` until its `.task` runs (which ImageRenderer does
        // not execute) → the loading skeleton renders deterministically.
        assertPairs("Discover · loading") {
            DiscoverView(
                repository: PreviewData.loadedRepo,
                bookDetailRepository: PreviewData.bookDetailInProgress,
                preferences: AppPreferences(keyPrefix: "test.discover-snap."),
                store: KeyValueStore(keyPrefix: "test.discover-snap.")
            )
        }
    }

    @Test("Discover — offline (cached content + quiet banner)")
    func discoverOffline() async {
        let repo = PreviewData.loadedRepo
        let model = DiscoverModel(repository: repo, userInterests: ["Productivity"])
        await model.fetch()
        await repo.setForcedError(.offline)
        await model.fetch()
        assertPairs("Discover · offline") {
            DiscoverView(model: model, bookDetailRepository: PreviewData.bookDetailInProgress)
        }
    }

    // MARK: - Book Detail

    @Test("Book Detail — populated (in-progress)")
    func detailPopulated() async {
        let model = BookDetailModel(
            bookId: "b-atomic-habits",
            repository: PreviewData.bookDetailInProgress
        )
        await model.fetch()
        assertPairs("Book Detail · populated") {
            NavigationStack { BookDetailView(model: model) }
        }
    }

    @Test("Book Detail — error (human copy + retry)")
    func detailError() async {
        let erroringRepo = FakeBookDetailRepository(
            manifest: PreviewData.atomicHabitsManifest,
            entitlement: PreviewData.proEntitlement,
            error: .offline
        )
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: erroringRepo)
        await model.fetch()
        assertPairs("Book Detail · error") {
            NavigationStack { BookDetailView(model: model) }
        }
    }
}
