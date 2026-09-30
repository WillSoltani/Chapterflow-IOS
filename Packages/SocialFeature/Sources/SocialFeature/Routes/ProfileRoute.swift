import CoreKit
import DesignSystem
import SwiftUI

/// The typed destinations the Profile tab pushes onto its own stack (NAV-02).
///
/// Both are screens `EngagementFeature` owns. They are named here — not
/// imported here — because `SocialFeature` does not depend on
/// `EngagementFeature` and must not start to (`scripts/ci/package-graph.json`).
/// The route is the name; ``ProfileEngagementDestinations`` supplies the screen.
public enum ProfileRoute: Routed {
    /// The streak screen: heatmap, shields, milestones.
    case streak
    /// Today's reading goal: the ring, the week, and the goal picker.
    case dailyGoal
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

    /// The routes this screen offers, in the order it offers them.
    ///
    /// A route the shell does not list gets no affordance AND no destination,
    /// so the two can never disagree.
    public let routes: [ProfileRoute]

    private let build: @MainActor (ProfileRoute) -> AnyView

    public init(
        routes: [ProfileRoute],
        build: @escaping @MainActor (ProfileRoute) -> AnyView
    ) {
        self.routes = routes
        self.build = build
    }

    /// Whether this shell offers `route` at all.
    public func offers(_ route: ProfileRoute) -> Bool {
        routes.contains(route)
    }

    /// The screen behind `route`, or `nil` when it is not offered.
    public func destination(for route: ProfileRoute) -> AnyView? {
        guard offers(route) else { return nil }
        return build(route)
    }
}

/// The Streak and Today's Goal entries of the Profile tab (invariant 15).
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
    let engagement: ProfileEngagementDestinations?

    var body: some View {
        if let engagement, !engagement.routes.isEmpty {
            VStack(spacing: .cfSpacing8) {
                ForEach(engagement.routes, id: \.self) { route in
                    switch route {
                    case .streak:
                        entry(route, icon: "flame", title: "Streak",
                              hint: "Opens your streak heatmap, shields and milestones")
                    case .dailyGoal:
                        entry(route, icon: "target", title: "Today's Goal",
                              hint: "Opens your daily reading goal and this week's activity")
                    }
                }
            }
        }
    }

    private func entry(
        _ route: ProfileRoute,
        icon: String,
        title: LocalizedStringKey,
        hint: LocalizedStringKey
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
    }
}
