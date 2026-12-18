import SwiftUI
import DesignSystem
import Persistence
import Networking
import CoreKit

// MARK: - Onboarding flow view

/// The first-run onboarding flow, presented full-screen immediately after sign-up.
///
/// Gates visibility on `AppPreferences.onboardingCompleted` — when the model sets
/// that flag, `AppRootView` automatically dismisses this cover.
public struct OnboardingFlowView: View {
    @State private var model: OnboardingModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        preferences: AppPreferences,
        repository: any OnboardingRepository,
        goalStore: DailyGoalStore,
        draftStore: OnboardingDraftStore,
        workPermit: SessionWorkPermit,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        reminderSink: (any OnboardingReminderSink)? = nil
    ) {
        _model = State(initialValue: OnboardingModel(
            preferences: preferences,
            repository: repository,
            goalStore: goalStore,
            draftStore: draftStore,
            workPermit: workPermit,
            analytics: analytics,
            reminderSink: reminderSink
        ))
    }

    /// Deterministic render-guard seam for an already-seeded model.
    init(model: OnboardingModel) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        ZStack {
            Color.cfBackground.ignoresSafeArea()

            if model.termsGate.holdsFlow {
                // The agreement holds every step after the value props until
                // acceptance is confirmed (NL-app-store-submission-09).
                TermsAgreementView(model: model)
                    .transition(stepTransition)
            } else {
                stepView
                    .transition(stepTransition)
            }
        }
        .animation(stepAnimation, value: model.currentStep)
        .animation(stepAnimation, value: model.termsGate.holdsFlow)
        .overlay(alignment: .top) {
            // Only the answering steps carry a progress indicator. The value
            // sequence has its own page dots, and the first shelf is an arrival
            // rather than another step to get through.
            if progressSteps.contains(model.currentStep), !model.termsGate.holdsFlow {
                progressIndicator
                    .padding(.top, 56)
                    .transition(.opacity)
            }
        }
        .safeAreaInset(edge: .bottom) { completionBanner }
        .overlay {
            if model.isLoading {
                Color.black.opacity(0.15)
                    .ignoresSafeArea()
                    .overlay(ProgressView().accessibilityLabel("Saving your setup"))
            }
        }
        .interactiveDismissDisabled(true)
        .task { await model.loadProgress() }
        .accessibilityElement(children: .contain)
    }

    // MARK: Motion

    /// The step change is where the flow's Named Transitions are actually spent,
    /// so both seams are keyed on the step being **arrived at**.
    ///
    /// `.animation(_:value:)` and `.transition(_:)` are both read from the body
    /// SwiftUI builds for the new value, so keying them on `model.currentStep`
    /// means the insertion of `.completed` carries the milestone curve while
    /// every other step carries the page curve. Before this, the shelf's own
    /// `.transition` was nested inside this one on the same inserted subtree and
    /// `shelfAnimation` had no production caller at all — the milestone curve was
    /// asserted in a test and never reached the screen.
    private var stepTransition: AnyTransition {
        Self.stepTransition(arrivingAt: model.currentStep, reduceMotion: reduceMotion)
    }

    private var stepAnimation: Animation? {
        Self.stepAnimation(arrivingAt: model.currentStep, reduceMotion: reduceMotion)
    }

    /// The transition for arriving at `step`: the first shelf is a milestone
    /// reveal, every other step is a page move. Both are the named transitions
    /// from ``OnboardingTransition``, which carry their own Reduce Motion
    /// cross-fade fallback.
    static func stepTransition(arrivingAt step: OnboardingStep, reduceMotion: Bool) -> AnyTransition {
        step == .completed
            ? OnboardingTransition.shelfReveal(reduceMotion: reduceMotion)
            : OnboardingTransition.page(reduceMotion: reduceMotion)
    }

    /// The curve for arriving at `step`.
    ///
    /// Named tokens only: DESIGN_LANGUAGE_SPEC §Motion forbids custom curves in
    /// feature code, and the `.easeInOut(duration: 0.35)` that used to live here
    /// was one. `.completed` is the milestone (`Motion.celebrate` via
    /// ``OnboardingTransition/shelfAnimation(reduceMotion:)``); everything else
    /// is the page curve (`Motion.standard`).
    static func stepAnimation(arrivingAt step: OnboardingStep, reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return step == .completed
            ? OnboardingTransition.shelfAnimation(reduceMotion: false)
            : OnboardingTransition.pageAnimation(reduceMotion: false)
    }

    /// The page case of ``stepTransition(arrivingAt:reduceMotion:)`` — every step
    /// except the first shelf. Reduce Motion replaces the horizontal slide with a
    /// plain cross-fade.
    static func stepTransition(reduceMotion: Bool) -> AnyTransition {
        stepTransition(arrivingAt: .welcome, reduceMotion: reduceMotion)
    }

    /// The page case of ``stepAnimation(arrivingAt:reduceMotion:)``. Reduce
    /// Motion drops the step animation entirely rather than shortening it.
    static func stepAnimation(reduceMotion: Bool) -> Animation? {
        stepAnimation(arrivingAt: .welcome, reduceMotion: reduceMotion)
    }

    // MARK: Completion feedback

    /// The failure / queued treatment for the completion write.
    ///
    /// A failed completion never hides the flow and never claims success: it
    /// offers Retry, and — because a durable pending record now exists — an
    /// explicit, truthfully-labelled way out so onboarding is not a dead end.
    @ViewBuilder
    private var completionBanner: some View {
        if let state = model.completionState.inlineState {
            VStack(spacing: .cfSpacing12) {
                CFInlineStateView(
                    state: state,
                    retryAction: CFInlineRetryAction("Try Again") {
                        Task { await model.retryCompletion() }
                    }
                )

                if model.completionState.failure != nil, model.hasQueuedCompletion {
                    Button("Continue — Finish Setup Later") {
                        Task { await model.continueWithQueuedCompletion() }
                    }
                    .cfTextStyle(.footnote)
                    .foregroundStyle(Color.cfAccent)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityHint(
                        "Your answers stay on this device and are sent the next time you open "
                            + "ChapterFlow with a connection."
                    )
                }
            }
            .padding(.horizontal, .cfSpacing24)
            .padding(.bottom, .cfSpacing12)
            .transition(.opacity)
        }
    }

    // MARK: Step content

    @ViewBuilder
    private var stepView: some View {
        switch model.currentStep {
        case .welcome:
            ValuePropSequenceView(model: model)
        case .interests:
            InterestsStepView(model: model)
        case .readingPrefs:
            ReadingPrefsStepView(model: model)
        case .dailyGoal:
            DailyGoalStepView(model: model)
        case .notifications:
            NotificationsStepView(model: model)
        case .completed:
            // Reached from the streak-setup pre-prompt, either answer. The
            // model's `advance()` already completes onboarding from this step,
            // so the shelf's own CTA needs no new terminal path — see
            // ``FirstShelfView``.
            FirstShelfView(model: model)
        }
    }

    // MARK: Progress dots

    private var progressIndicator: some View {
        HStack(spacing: .cfSpacing8) {
            ForEach(progressSteps, id: \.self) { step in
                Capsule()
                    .fill(step == model.currentStep ? Color.cfAccent : Color.cfSeparator)
                    .frame(width: step == model.currentStep ? 20 : 8, height: 8)
                    .animation(Motion.quick, value: model.currentStep)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progressLabel)
    }

    private let progressSteps: [OnboardingStep] = [
        .interests, .readingPrefs, .dailyGoal, .notifications,
    ]

    private var progressLabel: String { Self.progressLabel(for: model.currentStep) }

    /// "Step N of 4" for an answering step, `""` elsewhere. It follows Back:
    /// the label is read from the step on screen, never from a counter.
    static func progressLabel(for step: OnboardingStep) -> String {
        let steps: [OnboardingStep] = [.interests, .readingPrefs, .dailyGoal, .notifications]
        guard let idx = steps.firstIndex(of: step) else { return "" }
        return "Step \(idx + 1) of \(steps.count)"
    }
}

// MARK: - Shared button styles

/// The primary CTA button style used across all onboarding steps.
struct OnboardingPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .cfTextStyle(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing16)
            .background(
                Color.cfAccent.opacity(configuration.isPressed ? 0.8 : 1),
                // Buttons are `control` (12) on the ratified radius scale;
                // `.cfRadius16` here was the card radius on a button.
                in: RoundedRectangle(cornerRadius: CFCornerRadius.control)
            )
            .animation(Motion.quick, value: configuration.isPressed)
    }
}

// MARK: - Shared view helpers (used by step views)

/// Standard step header with icon, title, and subtitle.
func stepHeader(icon: String, title: String, subtitle: String) -> some View {
    VStack(spacing: .cfSpacing20) {
        Image(systemName: icon)
            .font(.cf(.display))
            .fontWeight(.light)
            .foregroundStyle(Color.cfAccent)
            .accessibilityHidden(true)

        VStack(spacing: .cfSpacing8) {
            Text(title)
                .font(.cf(.title))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            Text(subtitle)
                .font(.cf(.callout))
                .foregroundStyle(Color.cfContentSecondary)
                .multilineTextAlignment(.center)
        }
    }
    .padding(.horizontal, .cfSpacing24)
}

/// Standard primary continue button used across onboarding steps.
func continueButton(
    label: String,
    isEnabled: Bool,
    identifier: String,
    action: @escaping () -> Void
) -> some View {
    Button(action: action) {
        Text(label).frame(maxWidth: .infinity)
    }
    .buttonStyle(OnboardingPrimaryButtonStyle())
    .opacity(isEnabled ? 1 : 0.4)
    .disabled(!isEnabled)
    .animation(Motion.quick, value: isEnabled)
    .accessibilityIdentifier(identifier)
    .accessibilityLabel(label)
    .accessibilityHint(isEnabled ? "" : "Make a selection to continue")
}

// MARK: - Back (CR2-08)

/// Back on an answering step: returns one step and keeps every answer
/// (``OnboardingModel/goBack()``). Unavailable while a write is in flight.
struct OnboardingBackButton: View {
    let model: OnboardingModel

    var body: some View {
        Button {
            model.goBack()
        } label: {
            Label("Back", systemImage: "chevron.backward")
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
        }
        .cfTextStyle(.body)
        .foregroundStyle(Color.cfAccent)
        // Navigation chrome stops growing at AX2, as the system back button
        // does, so it never covers the step's own heading.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .disabled(!model.canGoBack)
        .accessibilityIdentifier("onboarding-back")
        .accessibilityLabel("Back")
    }
}

extension View {
    /// Places Back at the top leading corner of an answering step.
    func onboardingBack(_ model: OnboardingModel) -> some View {
        overlay(alignment: .topLeading) {
            OnboardingBackButton(model: model)
                .padding(.leading, .cfSpacing8)
        }
    }
}

// MARK: - Preview support

#if DEBUG

/// A preview container that starts the flow at a given step, using mock dependencies.
struct OnboardingFlowPreviewContainer: View {
    let step: OnboardingStep

    var body: some View {
        let defaults = UserDefaults(suiteName: "preview-onboarding")!
        let model = OnboardingModel(
            preferences: AppPreferences(defaults: defaults),
            repository: MockOnboardingRepository(),
            goalStore: DailyGoalStore(defaults: defaults),
            draftStore: OnboardingDraftStore(store: KeyValueStore(defaults: defaults)),
            workPermit: SessionWorkPermit()
        )
        model.currentStep = step
        return OnboardingFlowView(model: model)
    }
}

// MARK: - Previews

#Preview("Full Flow — light") {
    OnboardingFlowPreviewContainer(step: .welcome)
}

#Preview("Full Flow — dark") {
    OnboardingFlowPreviewContainer(step: .welcome)
        .preferredColorScheme(.dark)
}

#Preview("Full Flow — XXL type") {
    OnboardingFlowPreviewContainer(step: .welcome)
        .dynamicTypeSize(.accessibility3)
}
#endif
