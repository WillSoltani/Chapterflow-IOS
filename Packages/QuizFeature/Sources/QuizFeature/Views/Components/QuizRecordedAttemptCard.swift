import SwiftUI
import DesignSystem

/// The score the server recorded for this chapter's latest attempt, shown when a
/// reopened quiz is cooling down or already passed.
///
/// Every figure is the server's `quiz.result` block (``RecordedQuizAttempt``),
/// labelled as recorded by the server. Nothing here is computed on the device,
/// and the card is never built for a cache-served load (``QuizModel/serverRecordedScore``).
struct QuizRecordedAttemptCard: View {
    let attempt: RecordedQuizAttempt

    var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Label("Recorded by the server", systemImage: "checkmark.icloud")
                .font(.cf(.caption))
                .foregroundStyle(.secondary)
            Text("\(attempt.scorePercent)%")
                .font(.cf(.title))
                .foregroundStyle(Color.cfLabel)
                .monospacedDigit()
            Text("\(attempt.correctAnswers) of \(attempt.totalQuestions) correct")
                .font(.cf(.subhead))
                .foregroundStyle(.secondary)
            Text(Self.outcome(passed: attempt.passed))
                .font(.cf(.subhead))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing16)
        .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: CFCornerRadius.control))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(Self.spokenSummary(attempt)))
        .accessibilityIdentifier("quiz.recordedAttempt")
    }

    static func outcome(passed: Bool) -> LocalizedStringResource {
        passed ? "Passed" : "Not passed"
    }

    /// One sentence for VoiceOver, naming the server as the source.
    static func spokenSummary(_ attempt: RecordedQuizAttempt) -> LocalizedStringResource {
        attempt.passed
            ? "Recorded by the server: \(attempt.scorePercent) percent, \(attempt.correctAnswers) of \(attempt.totalQuestions) correct, passed"
            : "Recorded by the server: \(attempt.scorePercent) percent, \(attempt.correctAnswers) of \(attempt.totalQuestions) correct, not passed"
    }
}
