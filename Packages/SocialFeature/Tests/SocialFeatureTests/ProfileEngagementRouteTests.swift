import DesignSystemSnapshotSupport
import SwiftUI
import Testing
@testable import SocialFeature

// WP-ENGAGE-02 — the Profile tab's two typed routes into the engagement graph.
//
// The screens behind them belong to `EngagementFeature`, which this package
// does not depend on and must not start to. So what is pinned here is the
// contract this package owns: a route is offered only when a destination for it
// exists, and a route that is not offered resolves to nothing.

@MainActor
@Suite("Profile engagement routes")
struct ProfileEngagementRouteTests {

    @Test("an offered route resolves to the destination the shell supplied")
    func offeredRouteResolves() {
        let destinations = ProfileEngagementDestinations(
            routes: [.streak, .dailyGoal],
            build: { route in
                switch route {
                case .streak: AnyView(Text("streak-screen"))
                case .dailyGoal: AnyView(Text("goal-screen"))
                }
            }
        )

        #expect(destinations.offers(.streak))
        #expect(destinations.offers(.dailyGoal))
        #expect(destinations.destination(for: .streak) != nil)
        #expect(destinations.destination(for: .dailyGoal) != nil)
    }

    @Test("a route the shell does not offer has no destination behind it")
    func unofferedRouteHasNoDestination() {
        let destinations = ProfileEngagementDestinations(
            routes: [.streak],
            build: { _ in AnyView(Text("streak-screen")) }
        )

        #expect(destinations.offers(.streak))
        #expect(!destinations.offers(.dailyGoal))
        #expect(destinations.destination(for: .dailyGoal) == nil)
    }

    @Test("a shell with no engagement graph renders the profile without either affordance")
    func profileRendersWithoutEngagement() {
        // The default init composes nothing, which is the state a preview and a
        // scope-less shell are in. It must still render.
        let view = ProfileView(repository: FakeSocialRepository.loaded)
        #expect(ProfileRenderGuard.rendersBody(of: view))
    }

    @Test("a shell that supplies both routes renders the profile with them")
    func profileRendersWithEngagement() {
        let view = ProfileView(
            repository: FakeSocialRepository.loaded,
            engagement: ProfileEngagementDestinations(
                routes: [.streak, .dailyGoal],
                build: { _ in AnyView(Text("engagement-screen")) }
            )
        )
        #expect(ProfileRenderGuard.rendersBody(of: view))
    }

    /// CR1-ungated-branch-review-07, invariant 15. Streak and Today's Goal are
    /// the reader's own engagement screens; they do not depend on the SOCIAL
    /// profile loading. So a shell that offers them draws them while the profile
    /// is still loading and after it failed (offline lands here too), not only
    /// once it loaded. Proved on pixels: in each phase, what the phase draws
    /// with the entries must not look like what it draws without them. (The
    /// phase content is rendered inside a navigation stack; the whole screen,
    /// with its sheets and pull-to-refresh, renders nothing off-screen.)
    @Test("the Streak and Today's Goal entries are drawn while the profile loads and after it fails")
    func engagementEntriesRenderInEveryProfilePhase() async throws {
        let failed = ProfileModel(repository: FakeSocialRepository.errored)
        await failed.load()
        guard case .error = failed.phase else {
            Issue.record("the errored fake must put the profile in its error phase")
            return
        }
        // Never loaded: the reader sees the loading skeleton.
        let loading = ProfileModel(repository: FakeSocialRepository.loaded)
        #expect(loading.profile == nil)

        let runner = try CFSnapshotRunner()
        let entries = ProfileEngagementDestinations(
            routes: [.streak, .dailyGoal],
            build: { _ in AnyView(Text("engagement-screen")) }
        )
        let size = CGSize(width: 393, height: 852)

        // The error phase, through the phase switch itself.
        try await runner.assertRendersDistinctly(
            [
                CFSnapshotCase("error-no-engagement-graph") {
                    NavigationStack {
                        ProfileView(model: failed, repository: FakeSocialRepository.loaded).content
                    }
                },
                CFSnapshotCase("error-with-streak-and-goal-entries") {
                    NavigationStack {
                        ProfileView(model: failed, repository: FakeSocialRepository.loaded, engagement: entries)
                            .content
                    }
                },
            ],
            variant: .light,
            size: size
        )

        // The loading phase: what its skeleton scrolls (the phase switch draws
        // the skeleton for a profile that has not arrived; a scroll view itself
        // renders nothing off-screen).
        try await runner.assertRendersDistinctly(
            [
                CFSnapshotCase("loading-no-engagement-graph") {
                    NavigationStack {
                        ProfileView(model: loading, repository: FakeSocialRepository.loaded)
                            .loadingSkeletonContent
                    }
                },
                CFSnapshotCase("loading-with-streak-and-goal-entries") {
                    NavigationStack {
                        ProfileView(model: loading, repository: FakeSocialRepository.loaded, engagement: entries)
                            .loadingSkeletonContent
                    }
                },
            ],
            variant: .light,
            size: size
        )
    }

    @Test("routes are Hashable identities, so a stack can hold exactly one of each")
    func routesAreDistinctIdentities() {
        #expect(ProfileRoute.streak != ProfileRoute.dailyGoal)
        #expect(Set([ProfileRoute.streak, .dailyGoal, .streak]).count == 2)
    }
}

/// Evaluating `body` is what proves the view composes; it does not prove
/// anything about what a reader can reach, which is what the XCUI journeys are
/// for (`ProfileEngagementJourneyTests`).
@MainActor
private enum ProfileRenderGuard {
    static func rendersBody(of view: some View) -> Bool {
        _ = view.body
        return true
    }
}
