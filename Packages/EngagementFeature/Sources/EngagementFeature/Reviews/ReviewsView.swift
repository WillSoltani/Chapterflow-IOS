import SwiftUI
import DesignSystem
import Models
import CoreKit

// MARK: - ReviewsView

/// Hub view for the Reviews tab.
///
/// Shows today's due-card count, a "Start Session" CTA, and — separately from
/// that count — the grades this device is still holding for the server.
/// Presents ``ReviewSessionView`` as a full-screen cover when the user starts
/// a session.
///
/// Four outcomes are rendered as four different things, per
/// DESIGN_LANGUAGE_SPEC §State treatments: cards are due; nothing is due;
/// the deck is unknown because the device is offline; the load failed. "No
/// cards due" and "we could not load your cards" never look alike.
///
/// A *fifth* case is deliberately not one of those four: a refresh that fails
/// over a deck already on screen. That keeps the hero and adds an inline banner
/// — the full-screen failure is reserved for a load with nothing behind it, so
/// a transient 500 can never erase a deck the app still holds (AGENTS §15).
public struct ReviewsView: View {

    @State private var model: ReviewsModel
    @State private var showingSession: Bool = false

    public init(model: ReviewsModel) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: .cfSpacing24) {
                    if model.isShowingCachedDeck {
                        OfflineBannerView(
                            isOffline: true,
                            pendingCount: model.pendingGradeCount
                        )
                    }
                    if let failure = model.refreshFailure, showsRefreshBanner(for: failure) {
                        refreshFailureBanner(failure)
                    }
                    heroSection
                    if model.pendingGradeCount > 0 {
                        pendingBadge
                    }
                    if model.heldGradeCount > 0 {
                        heldBadge
                    }
                    if model.legacyHeldGradeCount > 0 {
                        legacyHeldBadge
                    }
                    actionSection
                }
                .padding(.horizontal, .cfSpacing16)
                .padding(.top, .cfSpacing24)
            }
            .navigationTitle("Reviews")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            .background(Color.cfGroupedBackground.ignoresSafeArea())
            .refreshable { await model.refresh() }
            .task { model.load() }
            #if os(iOS)
            .fullScreenCover(isPresented: $showingSession) {
                ReviewSessionView(model: model)
            }
            #else
            .sheet(isPresented: $showingSession) {
                ReviewSessionView(model: model)
            }
            #endif
            .onChange(of: model.sessionState) { _, newState in
                if case .inactive = newState { showingSession = false }
                if case .front = newState, !showingSession { showingSession = true }
            }
        }
    }

    // MARK: - Hero section

    @ViewBuilder
    private var heroSection: some View {
        switch model.loadState {
        case .idle, .loading:
            loadingHero
        case .loaded(let dueCount, let nextDue):
            if dueCount > 0 {
                loadedHero(dueCount: dueCount)
            } else {
                caughtUpHero(nextDue: nextDue)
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
    private func loadedHero(dueCount: Int) -> some View {
        CFCard {
            VStack(spacing: .cfSpacing16) {
                ZStack {
                    Circle()
                        .fill(Color.cfAccent.opacity(0.12))
                        .frame(width: 80, height: 80)
                    Image(systemName: "star.fill")
                        .font(.cf(.titleXL))
                        .foregroundStyle(Color.cfAccent)
                }

                VStack(spacing: .cfSpacing4) {
                    Text("\(dueCount)")
                        .font(.cfLargeTitle)
                        .foregroundStyle(Color.cfLabel)
                    Text(dueCount == 1 ? "card due today" : "cards due today")
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("^[\(dueCount) card](inflect: true) due today")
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
                actionLabel: "Try Again"
            ) {
                Task { await model.refresh() }
            }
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
                retryLabel: "Try Again"
            ) {
                Task { await model.refresh() }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing24)
        }
    }

    // MARK: - Refresh failure

    /// A refresh that failed over a deck that is still on screen.
    ///
    /// The count above stays exactly where it was and this says, inline, that it
    /// may not be current. ``errorHero(_:)`` is reserved for a load with nothing
    /// behind it: a transient failure must not erase a deck the app still holds
    /// (AGENTS §15).
    /// One banner per fact. ``OfflineBannerView`` above already says the deck is
    /// the cached one and how much is waiting to sync, so an offline refresh
    /// failure underneath it would be the same sentence twice.
    private func showsRefreshBanner(for error: AppError) -> Bool {
        if case .offline = error { return !model.isShowingCachedDeck }
        return true
    }

    private func refreshFailureBanner(_ error: AppError) -> some View {
        let isOffline: Bool = { if case .offline = error { return true }; return false }()
        return CFInlineStateView(
            state: CFInlineState(
                kind: isOffline ? .offline : .error,
                title: isOffline ? "Showing Your Saved Deck" : "Couldn't Refresh Your Cards",
                message: isOffline
                    ? "You're offline. This is the deck already on this device, so it may be out of date."
                    : "\(error.reviewsMessage) The count below is the one already on this device."
            ),
            retryAction: CFInlineRetryAction("Try Again") {
                Task { await model.refresh() }
            }
        )
    }

    // MARK: - Pending / held grade badges

    /// Graded here, not yet acknowledged. Deliberately worded as work in
    /// transit, never as a completed review.
    private var pendingBadge: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "arrow.up.circle")
                .foregroundStyle(Color.cfAccent)
                .accessibilityHidden(true)
            Text("^[\(model.pendingGradeCount) grade](inflect: true) saved on this device, waiting to sync")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
        }
        .padding(.horizontal, .cfSpacing12)
        .padding(.vertical, .cfSpacing8)
        .background(Color.cfAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: .cfRadius8))
        .accessibilityLabel("^[\(model.pendingGradeCount) grade](inflect: true) saved on this device, waiting to sync")
    }

    /// Held after repeated failures. Surfaced rather than allowed to vanish.
    private var heldBadge: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            // Phrased so nothing but the counted noun has to agree: pronoun and
            // verb agreement ("It's"/"They're") cannot be expressed in a
            // catalog at all, so it was a permanent English-only branch.
            Text("This device still holds ^[\(model.heldGradeCount) grade](inflect: true) that couldn't be sent.")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
        }
        .padding(.horizontal, .cfSpacing12)
        .padding(.vertical, .cfSpacing8)
        .background(Color.cfSecondaryFill.opacity(0.5), in: RoundedRectangle(cornerRadius: .cfRadius8))
        .accessibilityLabel("^[\(model.heldGradeCount) grade](inflect: true) could not be sent, still saved on this device")
    }

    /// Grades queued by an app version that predates account scoping.
    ///
    /// Worded as work held ON THIS DEVICE, never as "your grades": the legacy
    /// table carries no account, so this number may belong to a reader who is not
    /// the one signed in — which is exactly why the rows are held rather than
    /// replayed. Saying "your N grades" would show account B the depth of account
    /// A's old queue.
    private var legacyHeldBadge: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "archivebox")
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            // Four separate agreements in one sentence became one counted noun.
            // The wording is deliberately number-agnostic after that noun so it
            // stays true for one grade and for many, in any language.
            Text("This device still holds ^[\(model.legacyHeldGradeCount) review grade](inflect: true) from an earlier version. Without an account to match, none of it is sent.")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
        }
        .padding(.horizontal, .cfSpacing12)
        .padding(.vertical, .cfSpacing8)
        .background(Color.cfSecondaryFill.opacity(0.5), in: RoundedRectangle(cornerRadius: .cfRadius8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("This device still holds ^[\(model.legacyHeldGradeCount) review grade](inflect: true) from an earlier version. Without an account to match, none of it is sent.")
    }

    // MARK: - Action section

    /// The server's due count and the cards a session can actually ask are two
    /// different numbers: a grade this device has made and the server has not
    /// acknowledged keeps its card in the count (it is still owed) while
    /// withholding it from the session (asking it again would grade it twice).
    ///
    /// When that leaves nothing to ask, the CTA must not sit there enabled — a
    /// tap would do nothing visible at all, which is an unwired control
    /// (AGENTS §3, §14). It is disabled and the reason is written underneath.
    @ViewBuilder
    private var actionSection: some View {
        if case .loaded(let dueCount, _) = model.loadState, dueCount > 0 {
            VStack(spacing: .cfSpacing8) {
                Button {
                    model.startSession()
                } label: {
                    Text("Start Review Session")
                        .font(.cf(.headline))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, .cfSpacing16)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.cfAccent)
                .disabled(model.isLoading || model.isRefreshing || isStartBlocked)
                .accessibilityLabel(
                    isStartBlocked
                        ? "Start a review session"
                        : "Start a review session with \(model.reviewableCardCount) cards"
                )
                .accessibilityHint(startBlockedMessage ?? "")

                if let message = startBlockedMessage {
                    Text(message)
                        .font(.cfFootnote)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    /// Whether a session has anything it could ask right now.
    private var isStartBlocked: Bool { model.reviewableCardCount == 0 }

    /// Why the session cannot start, in the reader's terms. The model's own
    /// answer (set by a tap that found nothing) wins; otherwise it is derived
    /// from the deck already applied, so the button never reads as ready and
    /// unexplained.
    private var startBlockedMessage: String? {
        if let unavailable = model.sessionUnavailable {
            return Self.copy(for: unavailable)
        }
        guard isStartBlocked else { return nil }
        return Self.copy(
            for: model.pendingGradeCount > 0
                ? .gradesWaitingToSync(count: model.pendingGradeCount)
                : .nothingToAnswer
        )
    }

    /// These reach the reader through `Text(message)`, which renders a `String`
    /// verbatim — so before this they were user-facing copy that no catalog
    /// ever saw. `AttributedString(localized:)` is the `String`-returning form
    /// that still applies grammar agreement (`String(localized:)` does not),
    /// and each case is one whole sentence rather than two concatenated halves.
    private static func copy(for unavailable: ReviewsModel.SessionUnavailable) -> String {
        switch unavailable {
        case .gradesWaitingToSync(let count):
            let sentence = AttributedString(
                localized: "You've answered every card due today. ^[\(count) grade](inflect: true) still waiting to sync — the count above updates once the server has them."
            )
            return String(sentence.characters)
        case .nothingToAnswer:
            return String(
                localized: "You've answered every card due today. The count above updates once we can reach the server again."
            )
        }
    }
}

// MARK: - AppError description

private extension AppError {
    /// Human copy for a failed deck load. Raw codes, domains and server strings
    /// never reach the primary UI (DESIGN_LANGUAGE_SPEC §State treatments).
    var reviewsMessage: String {
        switch self {
        case .offline:           return "You're offline. We'll try again when you reconnect."
        case .unauthenticated,
             .reauthRequired:    return "Please sign in again to see your cards."
        case .rateLimited:       return "Too many requests just now. Give it a moment."
        case .notFound:          return "We couldn't find your review deck."
        case .decoding:          return "Your cards came back in a form we didn't understand."
        default:                 return "Something went wrong on our side."
        }
    }
}

// MARK: - Previews

#if DEBUG
import Networking
import Persistence

#Preview("Due cards (hub)", traits: .sizeThatFitsLayout) {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.seedForPreview(loadState: .loaded(dueCount: 7, nextDue: nil), reviewableCardCount: 7)
    return ReviewsView(model: model)
}

#Preview("Due, but every card is waiting to sync") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.seedForPreview(
        loadState: .loaded(dueCount: 5, nextDue: nil),
        pendingGradeCount: 5,
        reviewableCardCount: 0,
        sessionUnavailable: .gradesWaitingToSync(count: 5)
    )
    return ReviewsView(model: model)
}

#Preview("All caught up") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.loadState = .loaded(dueCount: 0, nextDue: Date().addingTimeInterval(86400))
    return ReviewsView(model: model)
}

#Preview("Loading state") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.loadState = .loading
    return ReviewsView(model: model)
}

#Preview("Pending offline badge") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.seedForPreview(loadState: .loaded(dueCount: 3, nextDue: nil), reviewableCardCount: 3)
    return ReviewsView(model: model)
}

#Preview("Error state") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.loadState = .error(.server(code: "boom", message: "", requestId: nil))
    return ReviewsView(model: model)
}

#Preview("Offline — deck unknown") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.loadState = .offline
    return ReviewsView(model: model)
}

#Preview("Refresh failed over a loaded deck") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.seedForPreview(
        loadState: .loaded(dueCount: 12, nextDue: nil),
        refreshFailure: .server(code: "boom", message: "", requestId: nil),
        reviewableCardCount: 12
    )
    return ReviewsView(model: model)
}

#Preview("Held work — pending, stuck, and legacy") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.seedForPreview(
        loadState: .loaded(dueCount: 4, nextDue: nil),
        pendingGradeCount: 2,
        heldGradeCount: 1,
        legacyHeldGradeCount: 3,
        reviewableCardCount: 2
    )
    return ReviewsView(model: model)
}

#Preview("Dark mode — due") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.seedForPreview(loadState: .loaded(dueCount: 12, nextDue: nil), reviewableCardCount: 12)
    return ReviewsView(model: model)
        .preferredColorScheme(.dark)
}

#Preview("XXL Dynamic Type — due") {
    let model = ReviewsModel(repository: ReviewsRepository(apiClient: MockAPIClient()))
    model.seedForPreview(loadState: .loaded(dueCount: 5, nextDue: nil), reviewableCardCount: 5)
    return ReviewsView(model: model)
        .dynamicTypeSize(.accessibility3)
}
#endif
