import SwiftUI
import DesignSystem

/// A single stat card shown in the profile stats grid (streak, books, points).
///
/// A figure the app does not know is drawn as a placeholder and read to
/// VoiceOver as not available — never as 0 (CR1-ungated-branch-review-04).
/// The card is read-only: it is not a button and not a link.
public struct ProfileStatItemView: View {

    private let icon: String
    private let content: Content
    private let label: String

    /// A known figure, already formatted.
    public init(icon: String, value: String, label: String) {
        self.icon = icon
        self.content = Content(value: value)
        self.label = label
    }

    /// A figure that may be unknown: `nil` draws the unknown placeholder.
    public init(
        icon: String,
        count: Int?,
        label: String,
        format: (Int) -> String = { $0.formatted() }
    ) {
        self.icon = icon
        self.content = Content(value: count.map(format))
        self.label = label
    }

    public var body: some View {
        VStack(spacing: .cfSpacing4) {
            Text(icon)
                .font(.system(size: 22))
            Text(content.valueText)
                .font(.cfTitle3)
                .foregroundStyle(content.isKnown ? Color.cfLabel : Color.cfSecondaryLabel)
                .contentTransition(.numericText())
            Text(label)
                .font(.cfCaption)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, .cfSpacing12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(content.spokenLabel(for: label))
    }

    /// What the card states, decided before it is drawn so a test can read it.
    struct Content: Equatable {
        /// The formatted figure, or `nil` when it is unknown.
        let value: String?

        var isKnown: Bool { value != nil }

        /// The figure as drawn: the value, or a dash while it is unknown.
        var valueText: String { value ?? "—" }

        /// What VoiceOver reads for the card labelled `label`.
        func spokenLabel(for label: String) -> String {
            guard let value else {
                return String(localized: "\(label): not available")
            }
            return String(localized: "\(value) \(label)")
        }
    }

    /// What this card states. Internal for tests.
    var statedContent: Content { content }
}

// MARK: - Preview

#if DEBUG
#Preview("ProfileStatItemView") {
    HStack(spacing: .cfSpacing8) {
        ProfileStatItemView(icon: "🔥", value: "14", label: "Streak")
        ProfileStatItemView(icon: "📚", count: nil, label: "Books")
        ProfileStatItemView(icon: "⚡", value: "4.2k", label: "Points")
    }
    .padding(.cfSpacing16)
    .background(Color.cfGroupedBackground)
}
#endif
