import SwiftUI
import DesignSystem

/// The colours of the quiz page. It is flat, so a material would have nothing to
/// blur: every surface on it is opaque, as in `CFCard`.
enum QuizSurface {
    /// The page behind the cards and the submit area.
    static var page: Color { .cfGroupedBackground }
    /// White on the light page; the lightest system background in Dark.
    static var card: Color { .cfTertiaryBackground }
}

/// The area under the scrolling questions. It has the page's colour and a
/// hairline along its top edge, so a card ends at a visible line.
struct QuizSubmitArea<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(QuizSurface.page)
        .overlay(alignment: .top) { Divider() }
    }
}

/// The quiz's one full-width action. While it is disabled it keeps the shape of
/// a button in gray; `.plain` would fade that shape to half its strength.
struct QuizPrimaryButtonStyle: ButtonStyle {
    static var disabledFill: Color { .cfFill }

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.cf(.headline))
            .frame(maxWidth: .infinity)
            .padding(.cfSpacing16)
            .background(
                isEnabled ? Color.cfAccent : Self.disabledFill,
                in: RoundedRectangle(cornerRadius: CFCornerRadius.control)
            )
            .foregroundStyle(isEnabled ? .white : Color.cfSecondaryLabel)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// An answer row draws its own state. After grading every row is disabled, and
/// `.plain` would fade the answers the reader came back to read.
struct QuizAnswerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
