import SwiftUI

/// The one-time AI-processing disclosure shown before anything is sent to
/// ChapterFlow's AI processor (NL-app-store-submission-07; OD-09, OD-21).
///
/// It names the processor (Anthropic) and, because one agreement unlocks every AI
/// feature, each action that sends text there and what it sends: a question (with
/// the recent questions and answers in that book's thread, the book, and the
/// chapter when the app knows it), a reflection the reader asks feedback on, and
/// a submitted scenario (with its book and chapter). It says the results are
/// AI-generated and can be wrong, links to the privacy policy, and offers
/// **Agree** and **Not now**. It lives in DesignSystem so every AI path presents
/// the same disclosure against the same `AIProcessingConsent`.
///
/// It records nothing itself: the presenter records consent in `onAgree` and
/// sends nothing in `onNotNow`. The copy is fixed (OD-21 owner approval pending)
/// and scrolls, with the two buttons pinned below it, so it is fully operable at
/// the largest accessibility text size.
public struct AIProcessingDisclosureView: View {
    /// The privacy policy (OD-21). The single place this file names it; it
    /// converges onto W2-PAYWALL's `ChapterFlowWebLinks.privacy` at integration.
    /// `internal` (not `private`) only so the package test can pin the value.
    static let privacyPolicyURL = URL(string: "https://app.chapterflow.ca/privacy")

    private let onAgree: () -> Void
    private let onNotNow: () -> Void

    /// - Parameters:
    ///   - onAgree: Record consent, then send what was waiting.
    ///   - onNotNow: Send nothing; keep what the user typed.
    public init(onAgree: @escaping () -> Void, onNotNow: @escaping () -> Void) {
        self.onAgree = onAgree
        self.onNotNow = onNotNow
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: .cfSpacing16) {
                Image(systemName: "sparkles")
                    .font(.cf(.titleXL))
                    .foregroundStyle(Color.cfAccent)
                    .accessibilityHidden(true)

                Text("Before you use AI features")
                    .font(.cf(.title))
                    .foregroundStyle(Color.cfLabel)
                    .accessibilityAddTraits(.isHeader)

                Text("Some features use Anthropic, an AI company. ChapterFlow sends text to Anthropic only when you:")
                    .font(.cf(.body))
                    .foregroundStyle(Color.cfLabel)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: .cfSpacing8) {
                    DisclosureBullet(text: Text("Ask about a book: your question, your recent questions and answers about it, and the book and chapter"))
                    DisclosureBullet(text: Text("Ask for feedback on a reflection: the reflection"))
                    DisclosureBullet(text: Text("Submit a scenario: the scenario, with its book and chapter"))
                }
                .accessibilityElement(children: .combine)

                Text("Answers and feedback are AI-generated and can be wrong. Check anything important against the book.")
                    .font(.cf(.body))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)

                if let url = Self.privacyPolicyURL {
                    Link(destination: url) {
                        Text("Read the Privacy Policy")
                            .font(.cf(.body))
                    }
                    .accessibilityHint(Text("Opens in your browser"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.cfSpacing24)
        }
        .safeAreaInset(edge: .bottom) { buttons }
        .background(Color.cfGroupedBackground)
        // A container element of its own: on a plain container the identifier
        // is pushed down onto every child, which replaced the Agree and Not now
        // buttons' own identifiers (measured in the Ask journey).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ai-disclosure")
    }

    private var buttons: some View {
        VStack(spacing: .cfSpacing12) {
            Button(action: onAgree) {
                Text("Agree")
                    .font(.cf(.headline))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.cfAccent)
            .controlSize(.large)
            .accessibilityIdentifier("ai-disclosure-agree")

            Button(action: onNotNow) {
                Text("Not now")
                    .font(.cf(.headline))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .accessibilityIdentifier("ai-disclosure-not-now")
        }
        .padding(.horizontal, .cfSpacing24)
        .padding(.vertical, .cfSpacing12)
        .background(Color.cfGroupedBackground)
    }
}

/// One "what is sent" line: a decorative dot and the item.
private struct DisclosureBullet: View {
    let text: Text

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
            Image(systemName: "circle.fill")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            text
                .font(.cf(.body))
                .foregroundStyle(Color.cfLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#if DEBUG
#Preview("AI disclosure") {
    AIProcessingDisclosureView(onAgree: {}, onNotNow: {})
}

#Preview("AI disclosure — AX5") {
    AIProcessingDisclosureView(onAgree: {}, onNotNow: {})
        .dynamicTypeSize(.accessibility5)
}
#endif
