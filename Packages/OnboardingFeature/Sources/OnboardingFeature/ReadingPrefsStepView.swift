import SwiftUI
import DesignSystem
import Persistence

// MARK: - Reading preferences step

/// ### Reading Order — where this answer is consumed (WP-ONB-02, AGENTS §3)
///
/// The chapter-order answer **does** have a live consumer on this account, so it
/// is asked rather than assumed. `POST /book/me/onboarding/complete` stores it at
/// `settings.onboarding.chapterOrder` (and hoists a top-level copy), and
/// `applyOnboardingDefaults` in the web app's `app/book/hooks/useBookPreferences.ts`
/// maps `"scenarios_first"` onto `reading.defaultChapterTab = "examples"`, which
/// `useReaderSettings` reads as the tab a chapter opens on. That is the same
/// function that maps `tone` and `dailyGoal`, the two answers this step and the
/// next already collect. Verified read-only against the deployed backend source
/// at `~/cf-wt/backend-ref`; no network was used.
///
/// **Honest limitation:** the consumer is the *web* reader. iOS's
/// `ReaderContentBuilder` still emits one fixed section order, so on this device
/// the answer changes nothing yet — honouring it here means reordering
/// `appendExamples` against `appendKeyTakeaways`, a `ReaderFeature` change
/// outside this package's write root. Removing the control would not make the
/// question go away: the client posts `chapterOrder` on every completion, so
/// dropping the picker silently writes the model default (`summary_first`) to
/// the account and takes the preference away from the user everywhere.
struct ReadingPrefsStepView: View {
    @Bindable var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            stepHeader(
                icon: "books.vertical",
                title: "How do you\nlike to learn?",
                subtitle: "Pick the teaching style ChapterFlow writes in, and where "
                    + "a chapter opens."
            )
            .padding(.top, .cfSpacing48)

            // Scrolls only when it has to. At default type on a normal phone the
            // two sections fit, and a scroll view that never scrolls just adds
            // rubber-banding; at accessibility sizes or on an SE the fallback
            // takes over. It also makes the step provable: `ImageRenderer` does
            // not rasterise `ScrollView` content, so the render guard below was
            // blind to everything inside it (see `readingOrderControlIsOnScreen`).
            ViewThatFits(in: .vertical) {
                choiceSections
                ScrollView { choiceSections }
            }

            Spacer(minLength: 0)

            continueButton(
                label: "Continue",
                isEnabled: true,
                identifier: "onboarding-reading-prefs-continue"
            ) {
                Task { await model.advance() }
            }
            .padding(.horizontal, .cfSpacing24)
            .padding(.bottom, .cfSpacing40)
        }
        .onboardingBack(model)
    }

    // MARK: Sections

    /// Everything the user answers on this step. Held as one sub-view so the
    /// scrolling and non-scrolling variants above cannot drift apart.
    private var choiceSections: some View {
        VStack(alignment: .leading, spacing: .cfSpacing32) {
            toneSection
            chapterOrderSection
        }
        .padding(.horizontal, .cfSpacing24)
        .padding(.top, .cfSpacing24)
        .padding(.bottom, .cfSpacing20)
    }

    private var toneSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            SectionLabel(text: "Teaching Tone")

            VStack(spacing: .cfSpacing8) {
                ForEach(toneOptions, id: \.tone) { option in
                    PreferenceRow(
                        title: option.title,
                        subtitle: option.description,
                        isSelected: model.readingTone == option.tone
                    ) {
                        model.readingTone = option.tone
                    }
                }
            }
        }
    }

    private var chapterOrderSection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            SectionLabel(text: "Reading Order")

            VStack(spacing: .cfSpacing8) {
                ForEach(Self.chapterOrderOptions, id: \.order) { option in
                    PreferenceRow(
                        title: option.title,
                        subtitle: option.description,
                        isSelected: model.chapterOrder == option.order
                    ) {
                        model.chapterOrder = option.order
                    }
                }
            }

            // Says exactly where the answer takes effect today. iOS's
            // ReaderContentBuilder does not read it yet, so promising anything
            // more here would be a claim the app cannot keep.
            Text("Applies to your ChapterFlow web reader today.")
                .font(.cfFootnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Data

    private struct ToneOption {
        let tone: ReadingTone
        let title: String
        let description: String
    }

    /// The offered chapter-order values. Exposed for the wiring test that asserts
    /// the control still covers every value the wire accepts, so a future
    /// ``ChapterOrder`` case cannot become unaskable without failing a test.
    struct ChapterOrderOption {
        let order: ChapterOrder
        let title: String
        let description: String
    }

    static let chapterOrderOptions: [ChapterOrderOption] = [
        ChapterOrderOption(
            order: .summaryFirst,
            title: "Summary First",
            description: "Start with the big idea, then see it in practice."
        ),
        ChapterOrderOption(
            order: .scenariosFirst,
            title: "Scenarios First",
            description: "Start with a real situation, then draw out the idea."
        ),
    ]

    private let toneOptions: [ToneOption] = [
        ToneOption(
            tone: .gentle,
            title: "Gentle",
            description: "Supportive, patient, and encouraging."
        ),
        ToneOption(
            tone: .direct,
            title: "Direct",
            description: "Clear, concise, and straight to the point."
        ),
        ToneOption(
            tone: .competitive,
            title: "Competitive",
            description: "Challenging and motivating — push your limits."
        ),
    ]
}

// MARK: - Shared sub-components

struct SectionLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.cfSubheadline)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .tracking(0.5)
    }
}

struct PreferenceRow: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: .cfSpacing16) {
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(title)
                        .font(.cfHeadline)
                        .foregroundStyle(Color.cfLabel)
                    Text(subtitle)
                        .font(.cfFootnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.cf(.title))
                    .foregroundStyle(isSelected ? Color.cfAccent : Color.cfSecondaryLabel)
                    .accessibilityHidden(true)
            }
            .padding(.cfSpacing16)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: .cfRadius12))
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.15), value: isSelected)
        .accessibilityLabel("\(title). \(subtitle)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var rowBackground: some ShapeStyle {
        isSelected
            ? AnyShapeStyle(Color.cfAccent.opacity(0.08))
            : AnyShapeStyle(Color.cfSecondaryBackground)
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Reading Prefs — light") {
    OnboardingFlowPreviewContainer(step: .readingPrefs)
}

#Preview("Reading Prefs — dark") {
    OnboardingFlowPreviewContainer(step: .readingPrefs)
        .preferredColorScheme(.dark)
}

#Preview("Reading Prefs — XXL type") {
    OnboardingFlowPreviewContainer(step: .readingPrefs)
        .dynamicTypeSize(.accessibility3)
}
#endif
