import SwiftUI
import Models
import DesignSystem

/// A single answer-choice button in a quiz question.
///
/// Visual states:
/// - **Idle**: unselected, tappable.
/// - **Selected**: highlighted with the brand accent.
/// - **Correct** (post-submission): green checkmark, correct answer revealed.
/// - **Incorrect** (post-submission): red X for the user's wrong pick; green
///   for the correct choice.
/// - **Review distractor** (post-submission): a choice that is neither the
///   answer nor the user's wrong pick.
///
/// Only the two active-quiz states are buttons. Every post-submission row is
/// disabled and drops the button trait, so the answer review offers nothing to
/// tap. The indicator scales with Dynamic Type relative to `.body`.
///
/// No correctness logic lives here — all state is injected from ``QuizModel``.
public struct QuizChoiceButton: View {

    public enum DisplayState: Sendable {
        case idle
        case selected
        case correct           // this choice is the server-confirmed correct answer
        case incorrectSelected // user picked this but it was wrong
        case reviewDistractor  // post-submission: neither the answer nor the user's pick
    }

    public let choice: QuizChoice
    public let state: DisplayState
    public let onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(choice: QuizChoice, state: DisplayState, onTap: @escaping () -> Void) {
        self.choice = choice
        self.state = state
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: onTap) {
            HStack(spacing: .cfSpacing12) {
                QuizChoiceIndicator(state: state)

                Text(choice.text)
                    .font(.cfBody)
                    .foregroundStyle(labelColor)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.cfSpacing16)
            .background(backgroundShape)
            .contentShape(RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .buttonStyle(.plain)
        .disabled(!Self.isInteractive(state))
        .accessibilityRemoveTraits(Self.isInteractive(state) ? [] : .isButton)
        .accessibilityAddTraits(state == .selected ? .isSelected : [])
        .accessibilityLabel(Self.spokenLabel(choiceText: choice.text, state: state))
        .animation(reduceMotion ? nil : .spring(response: 0.25), value: state)
    }

    // MARK: - Interaction and accessibility (one source for the body and its tests)

    /// Only an active-quiz row can be tapped. Every post-submission row is review.
    static func isInteractive(_ state: DisplayState) -> Bool {
        switch state {
        case .idle, .selected: true
        case .correct, .incorrectSelected, .reviewDistractor: false
        }
    }

    /// The traits the row presents: the body removes `.isButton` from every row
    /// that is not interactive and adds `.isSelected` to the active selection.
    static func presentedTraits(for state: DisplayState) -> AccessibilityTraits {
        var traits: AccessibilityTraits = isInteractive(state) ? .isButton : []
        if state == .selected { traits.formUnion(.isSelected) }
        return traits
    }

    /// What VoiceOver says. A review distractor is just its text: it was not
    /// selected and is not the answer, so it claims neither.
    static func spokenLabel(choiceText: String, state: DisplayState) -> String {
        switch state {
        case .idle, .reviewDistractor: choiceText
        case .selected: String(localized: "\(choiceText), selected")
        case .correct: String(localized: "\(choiceText), correct answer")
        case .incorrectSelected: String(localized: "\(choiceText), your answer, incorrect")
        }
    }

    // MARK: - Dynamic Type

    /// The indicator's side at the `.large` (default) text size.
    static let baseIndicatorSide: CGFloat = 24
    /// The glyph's share of the indicator (11 pt in 24 pt at the default size).
    static let glyphRatio: CGFloat = 11.0 / 24.0

    /// The indicator's side, scaled by the `.body` text style's point size at
    /// `size` over its size at `.large` (Apple's published Dynamic Type sizes).
    ///
    /// Read from the environment rather than `@ScaledMetric`: `@ScaledMetric`
    /// does not scale on a macOS host (measured: 24 pt at `.large` and at
    /// `.accessibility5`), so a package test could not see the growth it claims.
    static func indicatorSide(for size: DynamicTypeSize) -> CGFloat {
        let bodyPoints: CGFloat = switch size {
        case .xSmall: 14
        case .small: 15
        case .medium: 16
        case .large: 17
        case .xLarge: 19
        case .xxLarge: 21
        case .xxxLarge: 23
        case .accessibility1: 28
        case .accessibility2: 33
        case .accessibility3: 40
        case .accessibility4: 47
        case .accessibility5: 53
        @unknown default: 17
        }
        return (baseIndicatorSide * bodyPoints / 17).rounded()
    }

    // MARK: - Sub-views

    @ViewBuilder
    private var backgroundShape: some View {
        switch state {
        case .idle, .reviewDistractor:
            RoundedRectangle(cornerRadius: .cfRadius12)
                .fill(Color.cfSecondaryBackground)
        case .selected:
            RoundedRectangle(cornerRadius: .cfRadius12)
                .fill(Color.cfAccent.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: .cfRadius12)
                        .strokeBorder(Color.cfAccent, lineWidth: 1.5)
                )
        case .correct:
            RoundedRectangle(cornerRadius: .cfRadius12)
                .fill(Color.green.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: .cfRadius12)
                        .strokeBorder(Color.green.opacity(0.6), lineWidth: 1.5)
                )
        case .incorrectSelected:
            RoundedRectangle(cornerRadius: .cfRadius12)
                .fill(Color.red.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: .cfRadius12)
                        .strokeBorder(Color.red.opacity(0.6), lineWidth: 1.5)
                )
        }
    }

    private var labelColor: Color {
        switch state {
        case .idle, .reviewDistractor: return Color.cfLabel
        case .selected:  return .cfAccent
        case .correct:   return .green
        case .incorrectSelected: return .red
        }
    }
}

// MARK: - Indicator

/// The leading selection mark. Its side and glyph follow the environment's
/// Dynamic Type size (``QuizChoiceButton/indicatorSide(for:)``), so the mark
/// grows with the text instead of staying a fixed 24 pt.
struct QuizChoiceIndicator: View {
    let state: QuizChoiceButton.DisplayState

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let side = QuizChoiceButton.indicatorSide(for: dynamicTypeSize)
        indicator(glyphSide: side * QuizChoiceButton.glyphRatio)
            .frame(width: side, height: side)
    }

    private func glyph(_ symbol: Image, side: CGFloat) -> some View {
        symbol
            .resizable()
            .scaledToFit()
            .fontWeight(.bold)
            .frame(width: side, height: side)
    }

    @ViewBuilder
    private func indicator(glyphSide: CGFloat) -> some View {
        switch state {
        case .idle, .reviewDistractor:
            Circle()
                .strokeBorder(Color.cfSeparator, lineWidth: 1.5)
                .background(Circle().fill(Color.cfSecondaryBackground))
        case .selected:
            Circle()
                .fill(Color.cfAccent)
                .overlay(glyph(Image(systemName: "checkmark"), side: glyphSide).foregroundStyle(.white))
        case .correct:
            Circle()
                .fill(Color.green.opacity(0.15))
                .overlay(glyph(Image(systemName: "checkmark"), side: glyphSide).foregroundStyle(.green))
        case .incorrectSelected:
            Circle()
                .fill(Color.red.opacity(0.15))
                .overlay(glyph(Image(systemName: "xmark"), side: glyphSide).foregroundStyle(.red))
        }
    }
}
