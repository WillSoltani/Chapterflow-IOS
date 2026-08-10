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

            stepView
                .transition(stepTransition)
        }
        .animation(stepAnimation, value: model.currentStep)
        .overlay(alignment: .top) {
            if model.currentStep != .welcome {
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

    private var stepTransition: AnyTransition { Self.stepTransition(reduceMotion: reduceMotion) }

    private var stepAnimation: Animation? { Self.stepAnimation(reduceMotion: reduceMotion) }

    /// Reduce Motion replaces the horizontal slide with a plain cross-fade.
    static func stepTransition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
    }

    /// Reduce Motion drops the step animation entirely rather than shortening it.
    static func stepAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.35)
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
                    .font(.cf(.footnote))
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
            WelcomeStepView(model: model)
        case .interests:
            InterestsStepView(model: model)
        case .readingPrefs:
            ReadingPrefsStepView(model: model)
        case .dailyGoal:
            DailyGoalStepView(model: model)
        case .notifications:
            NotificationsStepView(model: model)
        case .completed:
            Color.clear
        }
    }

    // MARK: Progress dots

    private var progressIndicator: some View {
        HStack(spacing: .cfSpacing8) {
            ForEach(progressSteps, id: \.self) { step in
                Capsule()
                    .fill(step == model.currentStep ? Color.cfAccent : Color.cfSeparator)
                    .frame(width: step == model.currentStep ? 20 : 8, height: 8)
                    .animation(.easeInOut(duration: 0.25), value: model.currentStep)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progressLabel)
    }

    private let progressSteps: [OnboardingStep] = [
        .interests, .readingPrefs, .dailyGoal, .notifications,
    ]

    private var progressLabel: String {
        guard let idx = progressSteps.firstIndex(of: model.currentStep) else { return "" }
        return "Step \(idx + 1) of \(progressSteps.count)"
    }
}

// MARK: - Shared button styles

/// The primary CTA button style used across all onboarding steps.
struct OnboardingPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.cfHeadline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, .cfSpacing16)
            .background(
                Color.cfAccent.opacity(configuration.isPressed ? 0.8 : 1),
                in: RoundedRectangle(cornerRadius: .cfRadius16)
            )
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Shared view helpers (used by step views)

/// Standard step header with icon, title, and subtitle.
func stepHeader(icon: String, title: String, subtitle: String) -> some View {
    VStack(spacing: .cfSpacing20) {
        Image(systemName: icon)
            .font(.system(size: 52, weight: .light))
            .foregroundStyle(Color.cfAccent)
            .accessibilityHidden(true)

        VStack(spacing: .cfSpacing8) {
            Text(title)
                .font(.cfTitle1)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            Text(subtitle)
                .font(.cfCallout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }
    .padding(.horizontal, .cfSpacing24)
}

/// Standard primary continue button used across onboarding steps.
func continueButton(
    label: String,
    isEnabled: Bool,
    action: @escaping () -> Void
) -> some View {
    Button(action: action) {
        Text(label).frame(maxWidth: .infinity)
    }
    .buttonStyle(OnboardingPrimaryButtonStyle())
    .opacity(isEnabled ? 1 : 0.4)
    .disabled(!isEnabled)
    .animation(.easeInOut(duration: 0.2), value: isEnabled)
    .accessibilityLabel(label)
    .accessibilityHint(isEnabled ? "" : "Make a selection to continue")
}

// MARK: - Preview support

/// A preview container that starts the flow at a given step, using mock dependencies.
struct OnboardingFlowPreviewContainer: View {
    let step: OnboardingStep

    var body: some View {
        let defaults = UserDefaults(suiteName: "preview-onboarding")!
        let container = OnboardingFlowView(
            preferences: AppPreferences(defaults: defaults),
            repository: MockOnboardingRepository(),
            goalStore: DailyGoalStore(defaults: defaults),
            draftStore: OnboardingDraftStore(store: KeyValueStore(defaults: defaults)),
            workPermit: SessionWorkPermit()
        )
        container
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
