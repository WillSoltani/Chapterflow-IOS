import SwiftUI
import DesignSystem
import CoreKit

/// The Reviews hub's hero: the one region that answers "what is my deck?".
///
/// **This type exists so those answers can be rendered and compared.** They
/// were private branches of ``ReviewsView``, reachable only by driving the
/// whole screen — a `NavigationStack`, a `.task`, a repository, a full-screen
/// cover — so the only thing any test could assert about them was the model
/// case. That is precisely the assertion that stays green when "no cards due"
/// and "we couldn't load your cards" start rendering as the same picture. This
/// is the seam WP-SNAPSHOT-01 declares; the branches, copy, and accessibility
/// wiring are unchanged from ``ReviewsView``.
///
/// Four outcomes are four different things, per DESIGN_LANGUAGE_SPEC §State
/// treatments:
///
/// - **due** — a count, and it is the server's count. The server sends one
///   page, so the count is shown as the whole figure only when the read proved
///   nothing follows it; otherwise as a floor ("20+", spoken "at least 20").
/// - **caught up** — a calm designed end state, not an apology. Only when the
///   read reported zero due AND complete; a zero nothing proves is its own
///   picture (``unconfirmedEmptyHero``).
/// - **offline** — the deck is *unknown*, not empty. Unknown must never read
///   as "you have no cards".
/// - **error** — the load failed. A human sentence and one retry.
struct ReviewsHeroView: View {

    let loadState: ReviewsModel.LoadState
    /// Retry for the two recoverable states. The hero does not know how to
    /// refresh; the screen that owns the model does.
    let onRetry: () -> Void

    var body: some View {
        switch loadState {
        case .idle, .loading:
            loadingHero
        case .loaded(let dueCount, let nextDue, let completeness):
            if dueCount > 0 {
                loadedHero(dueCount: dueCount, completeness: completeness)
            } else if completeness == .exact {
                caughtUpHero(nextDue: nextDue)
            } else {
                unconfirmedEmptyHero
            }
        case .offline:
            offlineHero
        case .error(let error):
            errorHero(error)
        }
    }

    private var loadingHero: some View {
        CFCard {
            VStack(spacing: .cfSpacing16) {
                CFSkeleton()
                    .frame(width: 80, height: 80)
                    .clipShape(Circle())
                CFSkeleton()
                    .frame(width: 120, height: 24)
                    .clipShape(Capsule())
                CFSkeleton()
                    .frame(width: 180, height: 16)
                    .clipShape(Capsule())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
    }

    /// Cards are due. The number shown is the server's — a grade the server has
    /// not acknowledged never reduces it; it is reported separately below.
    ///
    /// A floor and a total are different pictures: the floor carries a stack
    /// symbol and a trailing "+", and is spoken "at least N".
    private func loadedHero(dueCount: Int, completeness: ReviewsDueCompleteness) -> some View {
        let isExact = completeness == .exact
        return CFCard {
            VStack(spacing: .cfSpacing16) {
                ZStack {
                    Circle()
                        .fill(Color.cfAccent.opacity(0.12))
                        .frame(width: 80, height: 80)
                    Image(systemName: isExact ? "star.fill" : "square.stack.3d.up.fill")
                        .font(.cf(.titleXL))
                        .foregroundStyle(Color.cfAccent)
                }

                VStack(spacing: .cfSpacing4) {
                    Group {
                        if isExact {
                            Text("\(dueCount)")
                        } else {
                            Text("\(dueCount)+")
                        }
                    }
                    .font(.cfLargeTitle)
                    .foregroundStyle(Color.cfLabel)
                    Group {
                        if isExact {
                            // Split-count layout: the number is a large-title figure in
                            // its own `Text` above, so `inflect` has nothing to agree with
                            // here — the count would have to move into this string, and
                            // that is a DESIGN_LANGUAGE_SPEC layout decision, not a
                            // string fix. Registered as such in
                            // `LocalizationGuardTests.manualPluralRegister` rather than
                            // hidden; the spoken label below carries the real rule.
                            Text(dueCount == 1 ? "card due today" : "cards due today")
                        } else {
                            // "N+" is always more than one card, so the caption needs
                            // no agreement branch.
                            Text("cards due today")
                        }
                    }
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    // A floor says what it is in words too, not only with a "+".
                    // Hidden from VoiceOver: the spoken label below already
                    // says "at least".
                    switch completeness {
                    case .exact:
                        EmptyView()
                    case .lowerBound:
                        floorNote("More are due after these.")
                    case .unknown:
                        floorNote("There may be more due after these.")
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
        .accessibilityElement(children: .combine)
        // VoiceOver reads one sentence, so the number and the noun are in the
        // same string and agreement is Foundation's, not a hand-written `== 1`
        // branch (docs/LOCALIZATION.md §5A). The visible caption above cannot do
        // this — its number lives in a different `Text` at a different type role.
        .accessibilityLabel(
            Text(AttributedString(localized: Self.spokenDueFigure(dueCount: dueCount, completeness: completeness)))
        )
    }

    private func floorNote(_ note: LocalizedStringKey) -> some View {
        Text(note)
            .font(.cf(.footnote))
            .foregroundStyle(Color.cfSecondaryLabel)
            .multilineTextAlignment(.center)
            .padding(.top, .cfSpacing4)
            .accessibilityHidden(true)
    }

    /// The sentence VoiceOver speaks for a due figure: the count itself when the
    /// read proved it complete, "at least" the count when it did not.
    static func spokenDueFigure(dueCount: Int, completeness: ReviewsDueCompleteness) -> LocalizedStringResource {
        completeness == .exact
            ? "^[\(dueCount) card](inflect: true) due today"
            : "At least ^[\(dueCount) card](inflect: true) due today"
    }

    /// Zero cards, but nothing proves zero is everything: a deck cached before
    /// the app recorded whether its figure was complete. Not "All caught up" —
    /// that is a claim only a complete read can make.
    private var unconfirmedEmptyHero: some View {
        CFCard {
            VStack(spacing: .cfSpacing12) {
                Image(systemName: "questionmark.folder")
                    .font(.cf(.titleXL))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityHidden(true)
                Text("No cards to show yet")
                    .font(.cf(.headline))
                    .foregroundStyle(Color.cfLabel)
                Text("We couldn't confirm whether cards are due. Pull to refresh to check.")
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
        .accessibilityElement(children: .combine)
    }

    /// Nothing is due — a designed, calm end state, not an apology and not the
    /// same shape as a failure.
    private func caughtUpHero(nextDue: Date?) -> some View {
        CFCard {
            CFEmptyState(
                systemImage: "checkmark.seal",
                title: "All caught up",
                description: nextDue.map {
                    "Your next review is \($0.formatted(.relative(presentation: .named)))."
                } ?? "New cards appear as you finish chapters."
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
    }

    /// The deck is unknown because the device is offline and nothing is cached.
    /// Unknown is not empty: this must never read as "you have no cards".
    private var offlineHero: some View {
        CFCard {
            CFEmptyState(
                systemImage: "wifi.slash",
                title: "You're offline",
                description: "Your due cards will be here when you reconnect.",
                actionLabel: "Try Again",
                action: onRetry
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
    }

    /// The load itself failed. A human sentence and one retry.
    private func errorHero(_ error: AppError) -> some View {
        CFCard {
            CFErrorState(
                title: "We couldn't load your cards",
                message: error.reviewsMessage,
                retryLabel: "Try Again",
                retry: onRetry
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
    }
}
