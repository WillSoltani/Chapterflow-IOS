// View-level guard for the retry affordance on the global search surface
// (WP-SEARCH-01, DESIGN_LANGUAGE_SPEC §State treatments).
//
// WHY THIS EXISTS
//
// The regression this file protects against is a *view* regression: the offline
// branch of `GlobalSearchView.statusHeader` once rendered a bare
// `OfflineBannerView` with no action, so `SearchModel.retry()` was unreachable
// from exactly the state where it is the only thing the user wants. Every other
// test in this package drives `retry()` on the model directly, so removing the
// retry control from the view would leave the whole suite green. These tests
// assert on the rendered view value instead.
//
// HOW IT WORKS
//
// A SwiftUI `body` is an ordinary value: a tree of structs whose stored
// properties `Mirror` can walk. ``RenderedView/inspect(_:)`` walks the real
// screen's body and reports which control types, string literals and
// `\.isEnabled` transforms are actually in it. No dependency is added.
//
// WHAT IT DOES AND DOES NOT PROVE
//
// - Proves: the offline / cached state renders the DS-00 offline banner AND an
//   enabled control labelled "Try Again", that the control disables itself and
//   relabels while a retry runs, and that a healthy state carries neither.
// - Does not prove: that the button's *action closure* calls `retry()`. Swift
//   cannot dynamically cast a function value back out of `Any`, so the stored
//   action is not invocable from a test. That half is covered on the model
//   (`SearchCancellationTests.retryFromOfflineRerunsSameQueryAndClearsBanner`,
//   `GuestSearchProvenanceTests.guestRetryFromOfflineKeepsTheQuery`).
// - Only *stored* view values are walked. A nested view's computed `body` is
//   not, and neither is a `ForEach` row builder. The status header is built
//   inline in `GlobalSearchView`, so it is in the tree; every assertion below
//   is paired with a positive anchor that proves the walk actually reached the
//   list content, so "not found" can never pass by simply not looking.

import Testing
import SwiftUI
import Foundation
import Models
import CoreKit
import Persistence
@testable import LibraryFeature

// MARK: - Structural inspection of a rendered SwiftUI tree

enum RenderedView {

    /// What a walk of a rendered view value found.
    ///
    /// `CustomStringConvertible` on purpose: Swift Testing prints every
    /// sub-expression of a failed `#expect`, and the raw tree is tens of
    /// thousands of characters of SwiftUI generics. The summary keeps a failure
    /// readable — control count, enabled flags, and the human-facing copy.
    struct Inspection: CustomStringConvertible {
        /// Concrete type name of every visited node.
        var typeNames: [String] = []
        /// Every `String` stored in the tree — `Text` keys, verbatim strings and
        /// accessibility labels all bottom out here.
        var literals: [String] = []
        /// Result of applying each `\.isEnabled` environment transform found in
        /// the tree to a `true` seed, i.e. `false` for a `.disabled(true)`.
        var isEnabledFlags: [Bool] = []
        /// `true` when the walk hit its node budget and stopped early — a
        /// truncated walk cannot support a "not present" claim.
        var isTruncated = false

        var buttonCount: Int {
            typeNames.count { $0.hasPrefix("Button<") }
        }

        func containsLiteral(_ literal: String) -> Bool {
            literals.contains(literal)
        }

        func containsView(named name: String) -> Bool {
            typeNames.contains { $0 == name || $0.hasPrefix("\(name)<") }
        }

        var description: String {
            let copy = literals
                .filter { $0.contains(" ") || $0 == "Books" || $0 == "Retrying" }
                .prefix(12)
            return """
                Inspection(nodes: \(typeNames.count), buttons: \(buttonCount), \
                isEnabledFlags: \(isEnabledFlags), truncated: \(isTruncated), \
                copy: \(Array(copy)))
                """
        }
    }

    /// Walks `view` and reports what the rendered value tree contains.
    @MainActor
    static func inspect(_ view: Any) -> Inspection {
        var result = Inspection()
        var budget = 200_000
        var visitedObjects: Set<ObjectIdentifier> = []
        walk(view, depth: 0, budget: &budget, visited: &visitedObjects, into: &result)
        result.isTruncated = budget <= 0
        return result
    }

    @MainActor
    private static func walk(
        _ value: Any,
        depth: Int,
        budget: inout Int,
        visited: inout Set<ObjectIdentifier>,
        into result: inout Inspection
    ) {
        guard depth <= 128, budget > 0 else { return }
        budget -= 1

        let mirror = Mirror(reflecting: value)
        result.typeNames.append(String(describing: mirror.subjectType))

        if let text = value as? String {
            result.literals.append(text)
            return
        }

        // `.disabled(_:)` lowers to an environment transform on `\.isEnabled`.
        // Read it by keypath rather than by "any `(inout Bool) -> Void`", so an
        // unrelated Bool transform can never be mistaken for the button's
        // enabled state.
        if let flag = enabledFlag(of: mirror) {
            result.isEnabledFlags.append(flag)
        }

        // Reference nodes (text storage, accessibility boxes) can form cycles.
        if mirror.displayStyle == .class {
            let identity = ObjectIdentifier(value as AnyObject)
            guard visited.insert(identity).inserted else { return }
        }

        for child in mirror.children {
            walk(child.value, depth: depth + 1, budget: &budget, visited: &visited, into: &result)
        }
    }

    /// Applies an `\.isEnabled` environment transform to an enabled seed, or
    /// returns `nil` when this node is not one.
    private static func enabledFlag(of mirror: Mirror) -> Bool? {
        var children = Array(mirror.children.map(\.value))
        guard children.contains(where: { ($0 as? WritableKeyPath<EnvironmentValues, Bool>) == \.isEnabled })
        else { return nil }
        children.removeAll { $0 is WritableKeyPath<EnvironmentValues, Bool> }
        for child in children {
            if let transform = child as? (inout Bool) -> Void {
                var flag = true
                transform(&flag)
                return flag
            }
        }
        return nil
    }
}

// MARK: - Tests

@Suite("Search — the retry affordance is in the rendered view")
@MainActor
struct SearchRetryAffordanceTests {

    private static func store() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    }

    private static func model(_ repository: any LibraryRepository) -> SearchModel {
        SearchModel(
            repository: repository,
            kvStore: store(),
            debounceInterval: .zero,
            clock: ManualClock()
        )
    }

    /// The real screen, inspected exactly as it is composed in production.
    private static func inspectScreen(_ model: SearchModel) -> RenderedView.Inspection {
        let inspection = RenderedView.inspect(GlobalSearchView(model: model).body)
        #expect(!inspection.isTruncated, "the walk must complete; a truncated tree proves nothing")
        return inspection
    }

    /// Drives the model into the production offline case: the repository
    /// *succeeds* off an unrevalidated cache and says so.
    private static func offlineCachedModel() async -> (SearchModel, GatedSearchRepository) {
        let repo = GatedSearchRepository()
        let model = Self.model(repo)
        await model.fetch()
        model.applyQueryNow("deep")
        await repo.setOffline(true)
        await model.fetch()
        #expect(model.isShowingCachedResultsOffline)
        #expect(model.hasResults)
        return (model, repo)
    }

    // MARK: - The finding this file exists for

    @Test("the offline / cached state renders the banner AND an enabled retry")
    func offlineStateOffersAnEnabledRetry() async {
        let (model, _) = await Self.offlineCachedModel()

        let screen = Self.inspectScreen(model)

        // Positive anchor: the walk reached the status header at all.
        #expect(
            screen.containsLiteral("Showing cached results."),
            "the offline state must label its results as cached"
        )
        #expect(
            screen.containsView(named: "OfflineBannerView"),
            "the offline state must keep the DS-00 offline treatment"
        )

        // The finding: a banner with no action strands the user.
        #expect(
            screen.containsLiteral("Try Again"),
            "the offline state must offer a retry control, not a dead-end banner"
        )
        #expect(screen.buttonCount >= 1, "the retry control must be a real button")
        #expect(
            !screen.isEnabledFlags.isEmpty,
            "the retry control's enabled state must be readable, or this guard proves nothing"
        )
        #expect(
            screen.isEnabledFlags.allSatisfy { $0 },
            "the retry control must be tappable while the user is stranded offline"
        )
    }

    @Test("the retained-results issue state offers the same retry")
    func transientIssueStateOffersTheSameRetry() async {
        let repo = GatedSearchRepository()
        let model = Self.model(repo)
        await model.fetch()
        model.applyQueryNow("deep")
        await repo.setError(.unauthenticated)
        await model.fetch()
        #expect(model.searchIssue != nil)
        #expect(model.hasResults)

        let screen = Self.inspectScreen(model)

        #expect(screen.containsLiteral("Try Again"))
        #expect(
            screen.isEnabledFlags.allSatisfy { $0 },
            "both degraded states carry the same live retry control"
        )
    }

    /// The control that proves the detector can report *absence*. Without it,
    /// every "the retry is there" assertion above could be passing on a walk
    /// that simply finds "Try Again" everywhere.
    @Test("a healthy populated state carries no status row and no retry")
    func healthyStateCarriesNoRetry() async {
        let model = Self.model(GatedSearchRepository())
        await model.fetch()
        model.applyQueryNow("deep")
        #expect(model.hasResults)
        #expect(!model.isShowingCachedResultsOffline)

        let screen = Self.inspectScreen(model)

        // Positive anchor: the walk really did reach the results list.
        #expect(
            screen.containsLiteral("Books"),
            "the walk must reach the results list, or 'not found' below is vacuous"
        )
        #expect(
            !screen.containsLiteral("Try Again"),
            "a healthy state must not nag with a retry control"
        )
        #expect(
            !screen.containsLiteral("Showing cached results."),
            "fresh results must never be labelled as cached"
        )
    }

    // MARK: - The control reports its own progress

    @Test("while a retry runs the control relabels and disables itself")
    func retryControlReportsItsOwnProgress() async {
        let (model, repo) = await Self.offlineCachedModel()

        // Park the retry's index load so the in-flight state is observable.
        await repo.armHold()
        model.retry()
        await repo.waitForParks()
        #expect(model.isRetrying)

        let screen = Self.inspectScreen(model)

        #expect(
            screen.containsLiteral("Retrying…"),
            "a tap must change something visible, or the control looks dead"
        )
        #expect(!screen.containsLiteral("Try Again"))
        #expect(
            screen.isEnabledFlags.contains(false),
            "the control must disable itself so repeated taps cannot stack index loads"
        )

        await repo.releaseAll()
        await waitUntil(timeout: .seconds(20)) { !model.isRetrying }
    }
}
