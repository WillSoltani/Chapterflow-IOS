import SwiftUI
import Models
import DesignSystem
#if canImport(UIKit)
import UIKit
#endif

/// Displays the server-graded quiz result.
///
/// - **Pass**: score, confetti, optional "next chapter unlocked" banner, and a Continue button.
/// - **Fail**: score, per-question review, and a live countdown to when the retry is eligible.
///   The countdown and the Try Again button read the same `TimelineView` date through
///   ``QuizModel/cooldownRemaining(at:)`` and ``QuizModel/canRetry(at:)``, so the label ticks
///   every second and the button enables itself at expiry with no state change.
///   The eligible instant is the device clock at grading plus the server's `cooldownSeconds`.
public struct QuizResultView: View {

    @Bindable var model: QuizModel
    public let onContinue: () -> Void
    public let onRetry: () -> Void
    /// Fired once when a *passing* result appears. Never fires on a failing result.
    public let onQuizPassed: () -> Void
    /// Whether the host's manifest lists a chapter after this one. The server
    /// unlocks N + 1 even past the last chapter, so an unlock alone never proves
    /// a next chapter exists (QUIZ-CONT). Defaults to `true` for hosts that do
    /// not know.
    public let nextChapterExists: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        model: QuizModel,
        onContinue: @escaping () -> Void,
        onRetry: @escaping () -> Void,
        onQuizPassed: @escaping () -> Void = {},
        nextChapterExists: Bool = true
    ) {
        self.model = model
        self.onContinue = onContinue
        self.onRetry = onRetry
        self.onQuizPassed = onQuizPassed
        self.nextChapterExists = nextChapterExists
    }

    private var result: QuizAttemptResult? { model.result }

    public var body: some View {
        ScrollView {
            VStack(spacing: .cfSpacing24) {
                if let result {
                    scoreSummary(result)

                    if result.passed {
                        passActions(result)
                    } else {
                        failActions(result)
                    }

                    questionReview(result)
                }
            }
            .padding(.cfSpacing20)
            .padding(.bottom, .cfSpacing48)
        }
        .overlay(alignment: .top) {
            // Confetti runs on top of everything, non-interactive; suppressed when Reduce Motion is on.
            if let result, result.passed, !reduceMotion {
                CFConfetti(isActive: true)
                    .frame(height: 400)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            if let result, result.passed {
                triggerSuccessHaptic()
                // A genuine, server-graded positive moment — let the host decide whether
                // this is a good time to ask for an App Store review.
                onQuizPassed()
            }
        }
    }

    // MARK: - Score summary

    private func scoreSummary(_ result: QuizAttemptResult) -> some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: result.passed ? "checkmark.seal.fill" : "xmark.seal.fill")
                .font(.system(size: 56))
                .foregroundStyle(result.passed ? Color.green : Color.red)
                .symbolEffect(.bounce, value: reduceMotion ? false : result.passed)
                .accessibilityHidden(true)

            Text(result.passed ? "Quiz Passed!" : "Not Quite")
                .font(.cfTitle1)
                .foregroundStyle(Color.cfLabel)

            Text("\(result.scorePercent)%")
                .font(.cfLargeTitle)
                .foregroundStyle(result.passed ? Color.green : Color.red)
                .accessibilityLabel("Score: \(result.scorePercent) percent")

            Text("\(result.correctCount) of \(result.totalQuestions) correct")
                .font(.cfSubheadline)
                .foregroundStyle(.secondary)

            if !result.passed {
                Text("You need \(model.passingScorePercent)% to pass.")
                    .font(.cfCallout)
                    .foregroundStyle(.secondary)
            }

            if Self.claimsNextChapterUnlocked(
                passed: result.passed,
                unlocked: model.unlockedNextChapter,
                nextChapterExists: nextChapterExists
            ) {
                nextChapterUnlockedBanner
            }
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(scoreSummaryA11yLabel(result))
    }

    private func scoreSummaryA11yLabel(_ result: QuizAttemptResult) -> String {
        var parts = [result.passed ? "Quiz passed" : "Quiz not passed"]
        parts.append("Score: \(result.scorePercent) percent")
        parts.append("\(result.correctCount) of \(result.totalQuestions) correct")
        if !result.passed {
            parts.append("You need \(model.passingScorePercent)% to pass")
        }
        if Self.claimsNextChapterUnlocked(
            passed: result.passed,
            unlocked: model.unlockedNextChapter,
            nextChapterExists: nextChapterExists
        ) {
            parts.append("Next chapter unlocked")
        }
        return parts.joined(separator: ". ")
    }

    // MARK: - Pass actions

    private func passActions(_ result: QuizAttemptResult) -> some View {
        Button(action: onContinue) {
            Label("Continue", systemImage: "arrow.right")
                .font(.cfHeadline)
                .frame(maxWidth: .infinity)
                .padding(.cfSpacing16)
                .background(Color.cfAccent, in: RoundedRectangle(cornerRadius: .cfRadius12))
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(Self.continueAccessibilityLabel(nextChapterExists: nextChapterExists)))
    }

    /// Whether the result says a next chapter is unlocked: a server-graded pass
    /// that unlocked N + 1, AND a host whose manifest lists a chapter N + 1.
    static func claimsNextChapterUnlocked(passed: Bool, unlocked: Bool, nextChapterExists: Bool) -> Bool {
        passed && unlocked && nextChapterExists
    }

    /// The pass button's spoken name. With no next chapter, Continue only closes
    /// the quiz, so it must not promise the next chapter.
    static func continueAccessibilityLabel(nextChapterExists: Bool) -> LocalizedStringResource {
        nextChapterExists ? "Continue to the next chapter" : "Continue. Closes the quiz."
    }

    // MARK: - Fail actions

    /// The banner and the button sit under ONE timeline and read its date, never
    /// a value captured when the result first rendered.
    private func failActions(_ result: QuizAttemptResult) -> some View {
        TimelineView(.periodic(from: Self.cooldownTickAnchor(now: .now, eligibleAt: model.retryEligibleAt), by: 1)) { context in
            let remaining = model.cooldownRemaining(at: context.date)
            let canRetry = model.canRetry(at: context.date)
            VStack(spacing: .cfSpacing12) {
                if remaining > 0 {
                    CooldownBanner(remaining: remaining)
                }

                Button(action: { Task { await model.retry() } }) {
                    Label("Try Again", systemImage: "arrow.clockwise")
                        .font(.cfHeadline)
                        .frame(maxWidth: .infinity)
                        .padding(.cfSpacing16)
                        .background(
                            canRetry ? Color.cfAccent : Color.cfSecondaryBackground,
                            in: RoundedRectangle(cornerRadius: .cfRadius12)
                        )
                        .foregroundStyle(canRetry ? .white : Color.cfTertiaryLabel)
                }
                .buttonStyle(.plain)
                .disabled(!canRetry)
                .accessibilityLabel(Text(Self.retryAccessibilityLabel(canRetry: canRetry, remaining: remaining)))
            }
        }
    }

    /// How far past the eligible instant the opening tick lands.
    static let cooldownTickLag: TimeInterval = 0.05

    /// Where the once-a-second timeline is anchored: the last whole second at or
    /// before `now` on a grid that puts one tick ``cooldownTickLag`` AFTER the
    /// eligible instant. So the countdown ticks every second and one render is
    /// certain to fall past the instant, where the gate reads open.
    ///
    /// Not a schedule that ends AT the instant: that one was measured on the
    /// iPhone 17 Pro simulator (iOS 26.5) freezing at "Retry in 0:01" with Try
    /// Again disabled, because no render landed at or after the instant. The
    /// timeline keeps ticking while the failed result is on screen.
    static func cooldownTickAnchor(now: Date, eligibleAt: Date?) -> Date {
        guard let eligibleAt else { return now }
        let opening = eligibleAt.addingTimeInterval(cooldownTickLag)
        let ahead = opening.timeIntervalSince(now)
        guard ahead > 0 else { return now }
        return opening.addingTimeInterval(-ahead.rounded(.up))
    }

    /// The Try Again button's spoken name at one instant of the timeline.
    static func retryAccessibilityLabel(canRetry: Bool, remaining: TimeInterval) -> LocalizedStringResource {
        canRetry
            ? "Try again"
            : "Retry available in \(CooldownBanner.spokenCountdown(remaining))"
    }

    // MARK: - Question review

    private func questionReview(_ result: QuizAttemptResult) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            Text("Answer Review")
                .font(.cfTitle3)
                .padding(.bottom, .cfSpacing4)

            if let session = model.session {
                ForEach(Array(session.questions.enumerated()), id: \.element.id) { index, question in
                    let qResult = result.questionResults.first { $0.questionId == question.questionId }
                    QuizQuestionCard(
                        index: index,
                        total: session.questions.count,
                        question: question,
                        selectedChoiceId: qResult?.selectedChoiceId,
                        questionResult: qResult,
                        onSelect: { _ in }  // read-only in review mode
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Next chapter banner

    private var nextChapterUnlockedBanner: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "lock.open.fill")
                .foregroundStyle(Color.cfAccent)
            Text("Next chapter unlocked!")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfAccent)
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
        .background(
            RoundedRectangle(cornerRadius: .cfRadius8)
                .fill(Color.cfAccent.opacity(0.1))
                .overlay(
                    RoundedRectangle(cornerRadius: .cfRadius8)
                        .strokeBorder(Color.cfAccent.opacity(0.3), lineWidth: 1)
                )
        )
        .accessibilityLabel("Next chapter is now unlocked")
    }

    // MARK: - Haptic

    private func triggerSuccessHaptic() {
        #if canImport(UIKit)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }
}

// MARK: - Cooldown banner

/// Countdown to the moment a failed quiz attempt can be retried.
///
/// It holds no clock of its own: the parent's `TimelineView` re-renders it every
/// second with ``QuizModel/cooldownRemaining(at:)`` at the timeline's date. The
/// eligible instant is the device clock at grading plus the server's
/// `cooldownSeconds`, so a device clock that jumps moves the countdown with it.
struct CooldownBanner: View {
    let remaining: TimeInterval

    var body: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "clock.fill")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Retry in \(Self.visibleCountdown(remaining))")
                .font(.cfSubheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .padding(.cfSpacing12)
        .background(
            RoundedRectangle(cornerRadius: .cfRadius12)
                .fill(Color.cfSecondaryBackground)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Retry available in \(Self.spokenCountdown(remaining))"))
    }

    /// Whole seconds left, rounded up: the label never reads 0:00 while the
    /// gate is still closed.
    static func wholeSeconds(_ remaining: TimeInterval) -> Int {
        max(0, Int(remaining.rounded(.up)))
    }

    /// `4:59`, in the locale's own digits and separator.
    static func visibleCountdown(_ remaining: TimeInterval) -> String {
        Duration.seconds(wholeSeconds(remaining)).formatted(.time(pattern: .minuteSecond))
    }

    /// `4 minutes, 59 seconds`, for VoiceOver.
    static func spokenCountdown(_ remaining: TimeInterval) -> String {
        Duration.seconds(wholeSeconds(remaining))
            .formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }
}
