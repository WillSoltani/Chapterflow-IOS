import CoreKit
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
                default: AnyView(Text("other-screen"))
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

    // MARK: - W2-SURFACES (CL-044, invariant 18)

    /// Every OD-07 surface has its own entry, and each entry opens.
    @Test("every engagement entry route opens a destination; link-only routes open without a row")
    func everyListedRouteOpensAndLinkRoutesHaveNoRow() {
        let entries: [ProfileRoute] = [
            .streak, .dailyGoal, .badges, .tier, .insightPoints, .journeys, .seasonalEvent, .commitments,
        ]
        let destinations = ProfileEngagementDestinations(
            routes: entries,
            linkRoutes: [.partners],
            build: { _ in AnyView(Text("screen")) }
        )
        for route in entries {
            #expect(destinations.offers(route), "\(route) must have an entry row")
            #expect(destinations.destination(for: route) != nil, "\(route) must open a screen")
        }
        // A link route opens, but has no entry row of its own.
        #expect(!destinations.offers(.partners))
        #expect(destinations.destination(for: .partners) != nil)
        // A journey's detail opens exactly when the journeys list is offered.
        #expect(destinations.destination(for: .journey(id: "j-habits")) != nil)
        #expect(!destinations.offers(.journey(id: "j-habits")))
    }

    /// The loaded profile draws Streak and Today's Goal above Reading Partners
    /// and the other surfaces after it, so the new rows never push the social
    /// rows off the first screen (`ProfileSocialJourneyTests`). Together the
    /// two placements draw every offered entry exactly once.
    @Test("the loaded profile places the daily habits before Reading Partners and the surfaces after it")
    func entriesSplitAroundReadingPartners() {
        let all: [ProfileRoute] = [
            .streak, .dailyGoal, .badges, .tier, .insightPoints, .journeys, .seasonalEvent, .commitments,
        ]
        let destinations = ProfileEngagementDestinations(routes: all, build: { _ in AnyView(Text("s")) })
        let habits = ProfileEngagementEntries(engagement: destinations, group: .dailyHabits).drawnRoutes
        let surfaces = ProfileEngagementEntries(engagement: destinations, group: .surfaces).drawnRoutes
        #expect(habits == [.streak, .dailyGoal])
        #expect(surfaces == [.badges, .tier, .insightPoints, .journeys, .seasonalEvent, .commitments])
        #expect(ProfileEngagementEntries(engagement: destinations).drawnRoutes == all)
        #expect(ProfileEngagementEntries(engagement: nil, group: .surfaces).drawnRoutes.isEmpty)
    }

    @Test("a journey detail cannot open when the journeys list is not offered")
    func journeyDetailNeedsTheJourneysListing() {
        let destinations = ProfileEngagementDestinations(
            routes: [.streak, .dailyGoal],
            build: { _ in AnyView(Text("screen")) }
        )
        #expect(destinations.destination(for: .journey(id: "j-habits")) == nil)
        #expect(destinations.destination(for: .seasonalEvent) == nil)
        #expect(destinations.destination(for: .partners) == nil)
    }

    /// OD-19: the remote shop switch has ONE place to gate — a single route for
    /// Insight Points and the Shop, listed once.
    @Test("Insight Points and the Shop are one route, so OD-19 can gate the shop in one place")
    func insightPointsAndShopAreOneRoute() {
        #expect(ProfileRoute.insightPoints.listing == .insightPoints)
        #expect(ProfileRoute.journey(id: "a").listing == .journeys)
        #expect(ProfileRoute.journey(id: "a") != ProfileRoute.journey(id: "b"))
    }

    @Test("a shell's router is the Profile stack, so a link can push a route onto it")
    func shellRouterDrivesTheProfileStack() {
        let router = Router()
        let destinations = ProfileEngagementDestinations(
            routes: [.tier],
            router: router,
            build: { _ in AnyView(Text("tier-screen")) }
        )
        #expect(destinations.router === router)
        router.push(ProfileRoute.tier)
        #expect(router.path == NavigationPath([ProfileRoute.tier]))
        let view = ProfileView(repository: FakeSocialRepository.loaded, engagement: destinations)
        #expect(ProfileRenderGuard.rendersBody(of: view))
    }

    @Test("routes are Hashable identities, so a stack can hold exactly one of each")
    func routesAreDistinctIdentities() {
        #expect(ProfileRoute.streak != ProfileRoute.dailyGoal)
        #expect(Set([ProfileRoute.streak, .dailyGoal, .streak]).count == 2)
    }
}

// V2-08 (W6-WIRE-SAFETY): an event or commitment named by id is reachable
// exactly when its hub is. Additions only.
@MainActor
@Suite("Profile id routes (V2-08)")
struct ProfileIdRouteListingTests {

    @Test("an event or commitment by id reports its hub as its listing")
    func idRoutesReportTheirHub() {
        #expect(ProfileRoute.event(id: "autumn").listing == .seasonalEvent)
        #expect(ProfileRoute.commitment(id: "c-1").listing == .commitments)
        #expect(ProfileRoute.event(id: "a") != ProfileRoute.event(id: "b"))
        #expect(ProfileRoute.commitment(id: "a") != ProfileRoute.commitment(id: "b"))
        #expect(ProfileRoute.event(id: "a") != ProfileRoute.seasonalEvent)
    }

    @Test("an id route opens exactly when its hub is offered or a link route, and never draws a row")
    func idRoutesOpenWithTheirHub() {
        let withHubs = ProfileEngagementDestinations(
            routes: [.streak, .dailyGoal, .commitments],
            linkRoutes: [.seasonalEvent, .partners],
            build: { _ in AnyView(Text("screen")) }
        )
        #expect(withHubs.destination(for: .event(id: "autumn")) != nil)
        #expect(withHubs.destination(for: .commitment(id: "c-1")) != nil)
        #expect(!withHubs.offers(.event(id: "autumn")))
        #expect(!withHubs.offers(.commitment(id: "c-1")))

        let withoutHubs = ProfileEngagementDestinations(
            routes: [.streak, .dailyGoal],
            build: { _ in AnyView(Text("screen")) }
        )
        #expect(withoutHubs.destination(for: .event(id: "autumn")) == nil)
        #expect(withoutHubs.destination(for: .commitment(id: "c-1")) == nil)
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
