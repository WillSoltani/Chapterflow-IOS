import SwiftUI

/// The single haptics map (DESIGN_LANGUAGE_SPEC §Haptics).
///
/// Feature code never calls `UIImpactFeedbackGenerator` directly — it names a
/// semantic event here and plays it through `sensoryFeedback`. Deliberate
/// choices from the spec: quiz-incorrect is `.warning`, never `.error` (a
/// learning app, not an alarm); there is no haptic on scroll or page-turn.
public enum Haptics: String, CaseIterable, Hashable, Sendable {
    /// Primary action confirm — start reading, submit quiz. `.impact(.medium)`.
    case primaryConfirm
    /// Selection change — theme picker, in-content tabs. `.selection`.
    case selection
    /// Quiz correct. `.success`.
    case quizCorrect
    /// Quiz incorrect. `.warning` (never `.error`).
    case quizIncorrect
    /// Streak / milestone celebration. `.success`, then a light impact at +120ms.
    case milestone
    /// Bookmark / highlight placed. `.impact(.light)`.
    case bookmarkPlaced
    /// Destructive confirm — delete note / account. `.warning`.
    case destructiveConfirm

    /// The primary feedback for this event.
    public var feedback: SensoryFeedback {
        switch self {
        case .primaryConfirm: .impact(weight: .medium)
        case .selection: .selection
        case .quizCorrect: .success
        case .quizIncorrect: .warning
        case .milestone: .success
        case .bookmarkPlaced: .impact(weight: .light)
        case .destructiveConfirm: .warning
        }
    }

    /// A sequenced secondary tap, if the spec pairs one with this event.
    /// Only `milestone` has one: a light impact at +120ms after `.success`.
    public var followUp: (feedback: SensoryFeedback, delayMilliseconds: Int)? {
        switch self {
        case .milestone: (.impact(weight: .light), 120)
        default: nil
        }
    }
}

public extension View {
    /// Plays the semantic haptic when `trigger` changes. The follow-up tap (if
    /// any) is emitted after its spec delay.
    func cfHaptic<T: Equatable>(_ event: Haptics, trigger: T) -> some View {
        modifier(CFHapticModifier(event: event, trigger: trigger))
    }
}

private struct CFHapticModifier<T: Equatable>: ViewModifier {
    let event: Haptics
    let trigger: T

    @State private var followUpTick = 0
    @State private var followUpTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        // Only events with a spec follow-up (currently `.milestone`) attach a
        // second `sensoryFeedback`; other events previously carried a dummy
        // `.selection` feedback wired to a tick that could never fire, which
        // is misleading structure even though it never played.
        if let followUp = event.followUp {
            content
                .sensoryFeedback(event.feedback, trigger: trigger)
                .sensoryFeedback(followUp.feedback, trigger: followUpTick)
                .onChange(of: trigger) { _, _ in
                    scheduleFollowUp(delayMilliseconds: followUp.delayMilliseconds)
                }
                .onDisappear { followUpTask?.cancel() }
        } else {
            content
                .sensoryFeedback(event.feedback, trigger: trigger)
        }
    }

    /// Cancels any in-flight follow-up before scheduling a new one, so a rapid
    /// re-trigger (or view teardown) can never fire a stale delayed haptic.
    private func scheduleFollowUp(delayMilliseconds: Int) {
        followUpTask?.cancel()
        followUpTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(Double(delayMilliseconds) / 1000))
            guard !Task.isCancelled else { return }
            followUpTick &+= 1
        }
    }
}
