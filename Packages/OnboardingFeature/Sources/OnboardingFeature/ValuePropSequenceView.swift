import SwiftUI
import DesignSystem

// MARK: - The value-prop sequence

/// The three screens a first-run user sees before they are asked for anything.
///
/// Three is the cap, not a target: DESIGN_LANGUAGE_SPEC's first-run section
/// allows at most three, and `firstRunSequenceIsCappedAtThreeScreens` fails if a
/// fourth is ever added. Each screen carries exactly one claim, and every claim
/// is something the app demonstrably does today — the previous welcome card
/// promised "daily reminders to keep your streak alive", which
/// ``NotificationsStepView`` documents the app cannot yet deliver, so that claim
/// is not repeated here.
///
/// Copy and symbols are `[owner-tunable]`: the strings are marked as such in
/// `scripts/l10n-comments.json`, which is the sidecar `scripts/l10n-extract.sh`
/// re-applies to the committed catalogs, so the marking survives re-extraction.
enum OnboardingValueProp: String, CaseIterable, Identifiable, Sendable {
    /// What the product is.
    case understand
    /// What it does with what you read.
    case retain
    /// What you get to keep.
    case progress

    var id: String { rawValue }

    /// 1-based position, used for the page indicator and the XCUI identifier.
    var position: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    /// The screen after this one, or `nil` at the end of the sequence.
    var next: OnboardingValueProp? {
        let index = position // already 1-based, so this is the *next* index
        guard index < Self.allCases.count else { return nil }
        return Self.allCases[index]
    }

    /// Stable identifier for the XCUI journey and the snapshot pins.
    var accessibilityIdentifier: String { "onboarding-valueprop-\(position)" }

    var symbol: String {
        switch self {
        case .understand: "book.pages"
        case .retain: "checkmark.circle"
        case .progress: "chart.line.uptrend.xyaxis"
        }
    }
}

// MARK: - One screen

/// A single value-prop screen: symbol, one claim, one supporting line.
///
/// Split out from the sequence so a snapshot pin can render exactly one screen
/// without driving the pager, and so the three screens cannot drift into three
/// different layouts.
struct ValuePropScreenView: View {
    let screen: OnboardingValueProp

    var body: some View {
        VStack(spacing: .cfSpacing32) {
            Image(systemName: screen.symbol)
                .font(.cf(.display))
                .fontWeight(.light)
                .foregroundStyle(Color.cfAccent)
                .accessibilityHidden(true)

            VStack(spacing: .cfSpacing16) {
                headline
                    .cfTextStyle(.titleXL)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)

                supporting
                    .cfTextStyle(.body)
                    .foregroundStyle(Color.cfContentSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, .cfSpacing32)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(screen.accessibilityIdentifier)
    }

    // Literal `Text` per case rather than strings held on the model: a
    // `LocalizedStringKey` literal at a `Text(…)` call site is what the
    // localization guard can see and what the extractor puts in the catalog.
    @ViewBuilder
    private var headline: some View {
        switch screen {
        case .understand: Text("Learn more from every book")
        case .retain: Text("Remember what you read")
        case .progress: Text("Watch it add up")
        }
    }

    @ViewBuilder
    private var supporting: some View {
        switch screen {
        case .understand:
            Text("Non-fiction, rewritten into chapters you can actually finish — at the depth you choose.")
        case .retain:
            Text("Every chapter ends in a quiz, and what you get wrong comes back for review.")
        case .progress:
            Text("Chapter by chapter, minute by minute. Your progress is yours and it stays with you.")
        }
    }
}

// MARK: - The sequence

/// The first screen after auth: a three-screen value sequence that lands on the
/// setup flow.
///
/// The page position lives here rather than on ``OnboardingModel`` deliberately.
/// WP-ONB-02 owns the durable resume record, and its unit is the *step*: a draft
/// at `.welcome` means "this account has answered nothing yet". Putting a page
/// index into that record would widen a contract this package is not allowed to
/// touch, in exchange for resuming a user two taps earlier into a sequence they
/// have not answered anything on.
struct ValuePropSequenceView: View {
    @Bindable var model: OnboardingModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var screen: OnboardingValueProp = .understand

    var body: some View {
        // The actions stay pinned below the scroll region rather than inside it,
        // which is ``ReadingPrefsStepView``'s shape and the half of it that
        // matters: wrapping the whole column made the CTA reachable only after a
        // scroll the screen gives no reason to expect. Measured at AX5 before
        // this: the sequence pushed its own "Skip setup" button to y = 843…902 pt
        // in an 874 pt window; then, with the CTA inside the scroll region, the
        // primary button was on screen but not hittable.
        VStack(spacing: 0) {
            pages

            pageIndicator

            actions
                .padding(.horizontal, .cfSpacing24)
                .padding(.top, .cfSpacing32)
                .padding(.bottom, .cfSpacing40)
        }
        .accessibilityElement(children: .contain)
    }

    /// The pager: whichever screen is current, centred in the space the pinned
    /// actions leave.
    private var pages: some View {
        VStack(spacing: 0) {
            Spacer(minLength: .cfSpacing24)

            ZStack {
                ForEach(OnboardingValueProp.allCases) { candidate in
                    if candidate == screen {
                        page(candidate)
                            .transition(OnboardingTransition.page(reduceMotion: reduceMotion))
                    }
                }
            }
            .animation(OnboardingTransition.pageAnimation(reduceMotion: reduceMotion), value: screen)

            Spacer(minLength: .cfSpacing24)
        }
    }

    /// One screen, scrolling only when it does not fit.
    ///
    /// The fit is decided **per screen**, inside the pager, and that placement is
    /// load-bearing rather than tidiness. Wrapping the whole pager in a single
    /// `ViewThatFits` made its measurement depend on a transition in flight: for
    /// the moment the leaving and entering screens are both in the `ZStack` the
    /// column measures roughly twice as tall, the branch flips, the subtree is
    /// rebuilt underneath the transition, and the sequence never arrives —
    /// measured on iPhone 17 / iOS 26.5 at the shipping type size, screen 3 never
    /// appeared and the journey sat waiting on it for 22 s. One screen's height
    /// does not depend on which branch its neighbour took, so deciding here
    /// cannot oscillate.
    ///
    /// `ViewThatFits` rather than an unconditional `ScrollView` because
    /// `ImageRenderer` does not rasterise one (measured: a ScrollView-wrapped
    /// screen renders as a blank canvas), so wrapping unconditionally would blank
    /// every snapshot pin in `FirstRunExperienceTests` while they went on passing.
    private func page(_ candidate: OnboardingValueProp) -> some View {
        ViewThatFits(in: .vertical) {
            ValuePropScreenView(screen: candidate)
            ScrollView { ValuePropScreenView(screen: candidate) }
        }
    }

    // MARK: Sections

    private var pageIndicator: some View {
        HStack(spacing: .cfSpacing8) {
            ForEach(OnboardingValueProp.allCases) { candidate in
                Capsule()
                    .fill(candidate == screen ? Color.cfAccent : Color.cfSeparator)
                    .frame(width: candidate == screen ? 20 : 8, height: 8)
            }
        }
        .animation(OnboardingTransition.pageAnimation(reduceMotion: reduceMotion), value: screen)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Screen \(screen.position) of \(OnboardingValueProp.allCases.count)")
    }

    private var actions: some View {
        VStack(spacing: .cfSpacing12) {
            Button(action: advance) {
                primaryLabel.frame(maxWidth: .infinity)
            }
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .accessibilityIdentifier("onboarding-valueprop-continue")
            .accessibilityLabel(isLastScreen ? "Get Started — begin onboarding" : "Continue")

            // The escape hatch stays on every screen: a value sequence a user
            // cannot leave is an advert, not an introduction.
            Button {
                Task { await model.skip() }
            } label: {
                Text("Skip setup")
                    .cfTextStyle(.footnote)
                    .foregroundStyle(Color.cfContentSecondary)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityIdentifier("onboarding-valueprop-skip")
            .accessibilityLabel("Skip setup — jump straight to the app")
        }
    }

    @ViewBuilder
    private var primaryLabel: some View {
        if isLastScreen {
            Text("Get Started")
        } else {
            Text("Continue")
        }
    }

    // MARK: Behaviour

    private var isLastScreen: Bool { screen.next == nil }

    private func advance() {
        if let next = screen.next {
            screen = next
        } else {
            Task { await model.advance() }
        }
    }
}

// MARK: - Named transitions

/// The onboarding half of DESIGN_LANGUAGE_SPEC §Motion's named transitions.
///
/// - Value-prop page → page reuses the spec's *chapter → next chapter* shape: a
///   horizontal push with a 12 pt parallax on the leaving page.
/// - The first-shelf reveal is the spec's *milestone* moment: `Motion.celebrate`.
///
/// Every one of them collapses to a cross-fade under Reduce Motion, which the
/// spec calls acceptance evidence rather than polish — so each is a pure
/// function of `reduceMotion` and is asserted directly.
enum OnboardingTransition {

    /// The parallax offset applied to the leaving page, in points (spec: 12).
    static let parallaxPoints: CGFloat = 12

    /// Value-prop page → page.
    static func page(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: .trailing).combined(with: .opacity),
            removal: .offset(x: -parallaxPoints).combined(with: .opacity)
        )
    }

    /// The curve for a page change. Spec: springs collapse to `.easeOut 0.2`.
    static func pageAnimation(reduceMotion: Bool) -> Animation {
        Motion.resolved(Motion.standard, reduceMotion: reduceMotion)
    }

    /// The first-shelf reveal — a milestone, not a navigation.
    static func shelfReveal(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .scale(scale: 0.96).combined(with: .opacity)
    }

    /// The curve for the first-shelf reveal.
    static func shelfAnimation(reduceMotion: Bool) -> Animation {
        Motion.resolved(Motion.celebrate, reduceMotion: reduceMotion)
    }
}

// MARK: - Previews

#Preview("Value prop 1 — light") {
    ValuePropScreenView(screen: .understand)
}

#Preview("Value prop 2 — dark") {
    ValuePropScreenView(screen: .retain)
        .preferredColorScheme(.dark)
}

#Preview("Value prop 3 — AX3 type") {
    ValuePropScreenView(screen: .progress)
        .dynamicTypeSize(.accessibility3)
}
