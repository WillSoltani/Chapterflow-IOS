import CoreKit
import DesignSystem
import SwiftUI

/// The typed destinations the Profile tab pushes onto its own stack (NAV-02).
///
/// Every one is a screen another package owns (`EngagementFeature`, or this
/// package's own pairs screen). They are named here — not imported here —
/// because `SocialFeature` does not depend on `EngagementFeature` and must not
/// start to (`scripts/ci/package-graph.json`). The route is the name;
/// ``ProfileEngagementDestinations`` supplies the screen.
public enum ProfileRoute: Routed {
    /// The streak screen: heatmap, shields, milestones.
    case streak
    /// Today's reading goal: the ring, the week, and the goal picker.
    case dailyGoal
    /// Earned badges, named from the bundled catalog.
    case badges
    /// The reader's tier and the server's per-metric progress to the next one.
    case tier
    /// Insight Points AND the Shop: ONE case on purpose (OD-19), so the remote
    /// switch that turns the shop off has exactly one place to gate.
    case insightPoints
    /// The journeys list; each journey's detail is pushed from it.
    case journeys
    /// One journey's detail, by id — what a `journeys/<id>` link names.
    case journey(id: String)
    /// The active seasonal event.
    case seasonalEvent
    /// One seasonal event, by id — what an `events/<id>` or `event/<id>` link
    /// names. It opens only while that event is the running one (V2-08).
    case event(id: String)
    /// The reader's commitments.
    case commitments
    /// One commitment's check-in, by id — what a `commitments/<id>` link names.
    case commitment(id: String)
    /// Reading partners — what a `partner` link names. Its entry is the
    /// Reading Partners row this screen always draws, not an engagement row.
    case partners

    /// The route whose listing makes this one reachable: a journey's detail is
    /// reachable exactly when the journeys list is, an event by id exactly when
    /// the seasonal-event screen is, a commitment by id exactly when the list is.
    public var listing: ProfileRoute {
        switch self {
        case .journey: return .journeys
        case .event: return .seasonalEvent
        case .commitment: return .commitments
        case .streak, .dailyGoal, .badges, .tier, .insightPoints, .journeys, .seasonalEvent, .commitments, .partners:
            return self
        }
    }
}

/// The engagement screens the Profile tab may push, injected by the app shell.
///
/// `AppFeature` depends on both packages, so it is the one place that can build
/// an `EngagementFeature` screen for a `SocialFeature` surface. It hands them
/// over here rather than teaching this package about the other one.
///
/// `nil` — the default — is the honest state for a preview, or for a shell that
/// composed no engagement graph for this screen. The affordances are then NOT
/// DRAWN at all: a row with a chevron that pushes nothing is a control that
/// appears to do something and does not (AGENTS §3).
@MainActor
public struct ProfileEngagementDestinations {

    /// The routes this screen offers an entry row for, in the order it draws them.
    public let routes: [ProfileRoute]

    /// Routes reachable only from a link or push (`partner`, an event link
    /// while no event is listed yet). They get a destination but no entry row.
    public let linkRoutes: [ProfileRoute]

    /// The Profile tab's stack, so the shell can push a route a link names.
    /// `nil` (a preview) leaves the screen on its own stack.
    public let router: Router?

    private let build: @MainActor (ProfileRoute) -> AnyView

    public init(
        routes: [ProfileRoute],
        linkRoutes: [ProfileRoute] = [],
        router: Router? = nil,
        build: @escaping @MainActor (ProfileRoute) -> AnyView
    ) {
        self.routes = routes
        self.linkRoutes = linkRoutes
        self.router = router
        self.build = build
    }

    /// Whether this shell offers an entry row for `route`.
    public func offers(_ route: ProfileRoute) -> Bool {
        routes.contains(route)
    }

    /// Whether `route` can be opened at all: it, or the route that lists it,
    /// is offered or is a link route.
    public func opens(_ route: ProfileRoute) -> Bool {
        routes.contains(route.listing) || linkRoutes.contains(route.listing)
    }

    /// The screen behind `route`, or `nil` when it cannot be opened. A route
    /// the shell neither lists nor names as a link gets no affordance AND no
    /// destination, so the two can never disagree.
    public func destination(for route: ProfileRoute) -> AnyView? {
        guard opens(route) else { return nil }
        return build(route)
    }
}

/// The engagement entries of the Profile tab (invariants 15, 18).
///
/// They open the reader's OWN engagement screens, which the session owns and
/// which do not depend on the social profile. So ``ProfileView`` draws them in
/// every phase — loading, loaded and failed (offline included) — not only once
/// the social profile loaded (CR1-ungated-branch-review-07). With no
/// destinations (no active scope, a preview) nothing is drawn.
///
/// No streak number is shown here. The only number that may stand on this
/// entry is the session streak model's confirmed value, which this package
/// cannot see; the social profile's `currentStreak` is not that value.
struct ProfileEngagementEntries: View {

    /// Which of the offered entries one placement draws. The loaded profile
    /// keeps the daily habits (Streak, Today's Goal) where they always were,
    /// above Reading Partners, and lists the other surfaces after it, so adding
    /// surfaces does not push the social rows off the first screen.
    enum Group: Sendable {
        case all
        case dailyHabits
        case surfaces

        func includes(_ route: ProfileRoute) -> Bool {
            let isHabit = route == .streak || route == .dailyGoal
            switch self {
            case .all: return true
            case .dailyHabits: return isHabit
            case .surfaces: return !isHabit
            }
        }
    }

    let engagement: ProfileEngagementDestinations?
    var group: Group = .all

    /// The offered routes this placement draws, in the shell's order.
    var drawnRoutes: [ProfileRoute] {
        engagement?.routes.filter(group.includes) ?? []
    }

    var body: some View {
        if !drawnRoutes.isEmpty {
            VStack(spacing: .cfSpacing8) {
                ForEach(drawnRoutes, id: \.self) { route in
                    row(for: route)
                }
            }
        }
    }

    @ViewBuilder
    private func row(for route: ProfileRoute) -> some View {
        switch route {
        case .streak:
            entry(route, icon: "flame", title: "Streak",
                  hint: "Opens your streak heatmap, shields and milestones", id: "streak")
        case .dailyGoal:
            entry(route, icon: "target", title: "Today's Goal",
                  hint: "Opens your daily reading goal and this week's activity", id: "dailyGoal")
        case .badges:
            entry(route, icon: "rosette", title: "Badges",
                  hint: "Opens the badges you have earned", id: "badges")
        case .tier:
            entry(route, icon: "chart.bar", title: "Tier",
                  hint: "Opens your tier and your progress to the next one", id: "tier")
        case .insightPoints:
            entry(route, icon: "sparkles", title: "Insight Points & Shop",
                  hint: "Opens your Insight Points balance and the shop", id: "insightPoints")
        case .journeys:
            entry(route, icon: "map", title: "Journeys",
                  hint: "Opens curated multi-book journeys", id: "journeys")
        case .seasonalEvent:
            entry(route, icon: "calendar", title: "Event",
                  hint: "Opens the event running now", id: "seasonalEvent")
        case .commitments:
            entry(route, icon: "checkmark.seal", title: "Commitments",
                  hint: "Opens the commitments you made at the end of chapters", id: "commitments")
        case .journey, .event, .commitment, .partners:
            // Reached from a list or a link, never from a row of their own.
            EmptyView()
        }
    }

    private func entry(
        _ route: ProfileRoute,
        icon: String,
        title: LocalizedStringKey,
        hint: LocalizedStringKey,
        id: String
    ) -> some View {
        NavigationLink(value: route) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(Color.cfAccent)
                    .frame(width: .cfIconSmall)
                Text(title)
                    .font(.cf(.body))
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            .padding(.cfSpacing16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: CFCornerRadius.card))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
        .accessibilityIdentifier("profile.entry.\(id)")
    }
}
