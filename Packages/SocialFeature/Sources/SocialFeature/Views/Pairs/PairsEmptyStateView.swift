import SwiftUI
import DesignSystem

/// The two ways the reading-partners list can be empty.
///
/// **This type exists so those two ways can be rendered and compared.** They
/// were private branches inside ``PairsView``, reachable only by driving a full
/// `List` inside a `NavigationStack` with a live repository — which is to say,
/// not renderable in a test at all, so the only thing anyone could assert about
/// them was the sentence. That left the actual distinction — that these two
/// facts do not look alike — untested. This is the seam WP-SNAPSHOT-01
/// declares; the branches, copy, spacing, and accessibility wiring are
/// unchanged from ``PairsView``.
///
/// An empty list that is empty BECAUSE of blocking is a different fact from
/// having no partners. Saying "invite a friend" to someone who has just blocked
/// their only partner would be both wrong and unkind, and the blocked case has
/// to offer the route back that the block itself removed.
struct PairsEmptyStateView: View {

    /// How many partners the list is hiding because the user blocked them.
    /// Zero means the list is genuinely empty, and that is a different screen.
    let hiddenByBlockCount: Int
    let repository: any SocialRepository
    let onInvite: () -> Void

    var body: some View {
        if hiddenByBlockCount > 0 {
            blockedEmptySection
        } else {
            noPartnersSection
        }
    }

    private var blockedEmptySection: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "hand.raised")
                .font(.system(size: 40))
                .foregroundStyle(Color.cfSecondaryLabel)
            VStack(spacing: .cfSpacing8) {
                Text("Nothing to show")
                    .font(.cfHeadline)
                    .foregroundStyle(Color.cfLabel)
                Text(PairsView.hiddenByBlockMessage(count: hiddenByBlockCount))
                    .font(.cfBody)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
            // The route out. This copy used to send the user to "their
            // profile" — a screen reached only through the very list the block
            // removed them from, which made blocking one-way.
            NavigationLink {
                BlockedPeopleView(repository: repository)
            } label: {
                Text("See Blocked People")
                    .font(.cfSubheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
            .accessibilityLabel("See who you've blocked")
            .accessibilityHint("Opens your blocked list, where you can unblock someone.")
            Button("Invite a Partner", action: onInvite)
                .buttonStyle(.borderedProminent)
                .tint(.cfAccent)
        }
        .padding(.vertical, .cfSpacing32)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .contain)
    }

    private var noPartnersSection: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "person.2")
                .font(.system(size: 40))
                .foregroundStyle(Color.cfSecondaryLabel)
            VStack(spacing: .cfSpacing8) {
                Text("No Reading Partners")
                    .font(.cfHeadline)
                    .foregroundStyle(Color.cfLabel)
                Text("Invite a friend to stay accountable. You can nudge each other and choose what to share.")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
            Button("Invite a Partner", action: onInvite)
                .buttonStyle(.borderedProminent)
                .tint(.cfAccent)
        }
        .padding(.vertical, .cfSpacing32)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}
