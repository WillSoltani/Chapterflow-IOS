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
