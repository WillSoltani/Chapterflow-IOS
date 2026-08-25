import SwiftUI
import DesignSystem

// MARK: - First shelf

/// The last screen of first run: what this account is now set up with, then the
/// app.
///
/// ### What it may claim (AGENTS §3, honest-state doctrine)
///
/// Everything on this screen is read back from the answers the user actually
/// gave and the stores those answers actually reached — the topics from
/// ``OnboardingModel/selectedInterestIds``, the goal from
/// ``OnboardingModel/dailyGoalMinutes``, the reminder line from
/// ``OnboardingModel/notificationsAuthorized``. Nothing here is decoration and
/// nothing is a promise about a screen this package does not own.
///
/// In particular it does **not** say the library now leads with these topics.
/// `DiscoverModel.userInterests` — the "For You" shelf that would consume them —
/// has no production caller on iOS today (`DiscoverView` is not mounted;
/// `HomeView` does not read `AppPreferences.interestIds`), and wiring it is a
/// `LibraryFeature` change outside WP-ONB-03's write roots. Saying "saved to
/// your account", which is exactly what happened, costs the screen nothing and
/// keeps it true.
struct FirstShelfView: View {
    @Bindable var model: OnboardingModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The chosen categories, in catalogue order so the list is stable across
    /// launches rather than in `Set` iteration order.
    private var chosenTopics: [InterestCategory] {
        defaultInterestCategories.filter { model.selectedInterestIds.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: .cfSpacing32)

            header

            Spacer(minLength: .cfSpacing24)

            summary
                .padding(.horizontal, .cfSpacing24)

            Spacer(minLength: .cfSpacing24)

            actions
                .padding(.horizontal, .cfSpacing24)
                .padding(.bottom, .cfSpacing40)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding-first-shelf")
        .transition(OnboardingTransition.shelfReveal(reduceMotion: reduceMotion))
    }

    // MARK: Sections

    private var header: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "books.vertical")
                .font(.cf(.display))
                .fontWeight(.light)
                .foregroundStyle(Color.cfAccent)
                .accessibilityHidden(true)

            Text("Your topics are set")
                .cfTextStyle(.titleXL)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            Text("Saved to your account, ready when you open the library.")
                .cfTextStyle(.body)
                .foregroundStyle(Color.cfContentSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, .cfSpacing32)
    }

    @ViewBuilder
    private var summary: some View {
        VStack(alignment: .leading, spacing: .cfSpacing20) {
            topics
            goal
            reminder
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing20)
        .background(Color.cfSurfaceSecondary, in: RoundedRectangle(cornerRadius: .cfRadius16))
    }

    @ViewBuilder
    private var topics: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            // A literal at a `Text` sink rather than `SectionLabel(text:)`:
            // that helper takes a `String`, so its copy resolves to the
            // verbatim initialiser and can never reach a string catalog.
            Text("Topics")
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfContentSecondary)
                .textCase(.uppercase)
                .tracking(0.5)

            if chosenTopics.isEmpty {
                // Skipping the interests step is allowed, so this state is
                // reachable and gets designed copy rather than an empty box.
                Text("None picked — the library opens on everything.")
                    .cfTextStyle(.footnote)
                    .foregroundStyle(Color.cfContentSecondary)
                    .accessibilityIdentifier("onboarding-first-shelf-topics-empty")
            } else {
                FirstShelfTopicRow(topics: chosenTopics)
            }
        }
    }

    private var goal: some View {
        FirstShelfFactRow(
            symbol: "target",
            identifier: "onboarding-first-shelf-goal"
        ) {
            Text("\(model.dailyGoalMinutes) minutes a day")
        }
    }

    /// The reminder line is the honesty test of this screen: it reports the
    /// answer the user actually gave, including the case where they declined,
    /// and it repeats ``NotificationsStepView``'s standing limitation rather
    /// than implying a notification will arrive tonight.
    ///
    /// It reads the *pre-prompt decision*, not `notificationsAuthorized`. On the
    /// accepting path the system dialog has not been spent yet — that happens on
    /// the closing tap below — so the authorization verdict is still unknown
    /// here, and unknown must not be drawn as "off".
    @ViewBuilder
    private var reminder: some View {
        FirstShelfFactRow(
            symbol: acceptedReminders ? "bell.badge" : "bell.slash",
            identifier: "onboarding-first-shelf-reminder"
        ) {
            if acceptedReminders {
                Text("Daily reminder saved — reminders aren't sending yet.")
            } else {
                Text("No daily reminder. You can turn one on in Settings.")
            }
        }
    }

    /// `true` when the user said yes at streak setup, whether or not iOS has
    /// been asked yet.
    private var acceptedReminders: Bool {
        model.notificationPrePromptDecision == .accepted || model.notificationsAuthorized == true
    }

    private var actions: some View {
        VStack(spacing: .cfSpacing12) {
            // Says what the next tap will actually do. The system permission
            // dialog is a one-shot resource and it is spent here, at the moment
            // the user commits — announcing it beforehand is the difference
            // between a prompt that makes sense and one that ambushes.
            if model.owesSystemNotificationPrompt {
                Text("iOS will ask you to allow notifications next.")
                    .cfTextStyle(.footnote)
                    .foregroundStyle(Color.cfContentSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("onboarding-first-shelf-system-prompt-notice")
            }

            Button {
                Task {
                    if model.owesSystemNotificationPrompt {
                        await model.requestNotificationsAndAdvance()
                    } else {
                        await model.advance()
                    }
                }
            } label: {
                Text("Start Reading").frame(maxWidth: .infinity)
            }
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .accessibilityIdentifier("onboarding-first-shelf-start")
            .accessibilityLabel("Start Reading — finish setup and open the library")
        }
    }
}

// MARK: - Rows

/// The chosen topics as wrapping chips.
private struct FirstShelfTopicRow: View {
    let topics: [InterestCategory]

    var body: some View {
        // `Layout`-free wrapping: a fixed-column grid keeps the row deterministic
        // for the snapshot pins and readable at accessibility type sizes, where
        // a single line of chips would clip.
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: .cfSpacing8),
                      GridItem(.flexible(), spacing: .cfSpacing8)],
            alignment: .leading,
            spacing: .cfSpacing8
        ) {
            ForEach(topics) { topic in
                HStack(spacing: .cfSpacing8) {
                    Image(systemName: topic.systemImage)
                        .accessibilityHidden(true)
                    Text(topic.title)
                        .lineLimit(1)
                }
                .cfTextStyle(.subhead)
                .foregroundStyle(Color.cfAccent)
                .padding(.vertical, .cfSpacing8)
                .padding(.horizontal, .cfSpacing12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.cfAccent.opacity(0.1), in: Capsule())
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("onboarding-first-shelf-topic-\(topic.title)")
            }
        }
    }
}

/// One symbol-plus-line fact about the account's new setup.
private struct FirstShelfFactRow<Content: View>: View {
    let symbol: String
    let identifier: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: .cfSpacing12) {
            Image(systemName: symbol)
                .foregroundStyle(Color.cfAccent)
                .frame(width: .cfIconSmall)
                .accessibilityHidden(true)

            content
                .cfTextStyle(.callout)
                .foregroundStyle(Color.cfContentPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Previews

#Preview("First shelf — light") {
    OnboardingFlowPreviewContainer(step: .completed)
}

#Preview("First shelf — dark") {
    OnboardingFlowPreviewContainer(step: .completed)
        .preferredColorScheme(.dark)
}
