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
/// In particular it does **not** say the library now leads with these topics:
/// whether a library surface reads `AppPreferences.interestIds` is
/// `LibraryFeature`'s, outside this package, so the screen promises nothing
/// about it. It says where the answers are, and only what is true: "saved to
/// your account" once this process's latest progress PATCH returned 2xx and no
/// answer changed after it (``OnboardingModel/answersConfirmedByAccount``),
/// otherwise that they are saved on this device and reach the account when
/// setup completes (CR2-07).
struct FirstShelfView: View {
    @Bindable var model: OnboardingModel

    @Environment(\.dynamicTypeSize) private var typeSize

    /// The chosen categories, in catalogue order so the list is stable across
    /// launches rather than in `Set` iteration order.
    private var chosenTopics: [InterestCategory] {
        defaultInterestCategories.filter { model.selectedInterestIds.contains($0.id) }
    }

    var body: some View {
        // The CTA is pinned below the scroll region — see ``ValuePropSequenceView``
        // for the measurement behind that. What scrolls is decided by the **type
        // size**, not by a fit, and that is the one thing on this screen where
        // the obvious mechanism is the wrong one.
        //
        // Both alternatives were measured on iPhone 17 / iOS 26.5:
        //
        // - with no scroll container at all, the shelf is fine at the shipping
        //   size and its "Start Reading" button is unreachable at AX5;
        // - with `ViewThatFits`, AX5 is fine and the shipping size never renders
        //   the shelf at all — the fit is measured inside a subtree the flow is
        //   inserting with the milestone transition, so the branch never settles
        //   and the journey sat waiting on an absent screen for 22 s.
        //
        // The type size is an input that does not depend on layout, so it cannot
        // oscillate, and it is the input that actually decides the question. The
        // cost is honest and recorded where it matters: `ImageRenderer` does not
        // rasterise a `ScrollView`, so the AX rows of `firstShelfPinsAcrossTheMatrix`
        // pin an empty canvas and say so — the accessibility-size evidence for
        // this screen is `FirstRunJourneyAccessibilityTests`, on a device.
        VStack(spacing: 0) {
            Spacer(minLength: .cfSpacing32)

            if typeSize.isAccessibilitySize {
                ScrollView { summaryRegion }
            } else {
                summaryRegion
            }

            Spacer(minLength: .cfSpacing24)

            actions
                .padding(.horizontal, .cfSpacing24)
                .padding(.bottom, .cfSpacing40)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding-first-shelf")
        // The milestone reveal is applied by ``OnboardingFlowView`` at the
        // insertion point, not here. A `.transition` here as well nested two
        // transitions on the same inserted subtree, so which one the shelf
        // actually got was not decidable — and the flow is the only place that
        // knows the arrival is a milestone rather than another page.
    }

    /// The scrolling region: what this account is now set up with.
    private var summaryRegion: some View {
        VStack(spacing: .cfSpacing24) {
            header

            summary
                .padding(.horizontal, .cfSpacing24)
        }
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

            savedLine
                .cfTextStyle(.body)
                .foregroundStyle(Color.cfContentSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("onboarding-first-shelf-saved")
        }
        .padding(.horizontal, .cfSpacing32)
    }

    /// Where the answers are: the account only after a confirmed save.
    private var savedLine: Text {
        model.answersConfirmedByAccount
            ? Text("Saved to your account, ready when you open the library.")
            : Text("Saved on this device. Your answers reach your account when setup completes.")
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
        .background(Color.cfSurfaceSecondary, in: RoundedRectangle(cornerRadius: CFCornerRadius.card))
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
    /// and it names the permission the reminder still depends on rather than
    /// implying a notification will arrive tonight.
    ///
    /// It reads ``OnboardingModel/expectsDailyReminder``. On the accepting path the
    /// system dialog has not been spent yet — that happens on the closing tap
    /// below — so the authorization verdict is still unknown here, and unknown
    /// must not be drawn as "off". A refusal must: the shelf stays on screen when
    /// the completion write fails.
    @ViewBuilder
    private var reminder: some View {
        FirstShelfFactRow(
            symbol: model.expectsDailyReminder ? "bell.badge" : "bell.slash",
            identifier: "onboarding-first-shelf-reminder"
        ) {
            if model.expectsDailyReminder {
                Text("Daily reminder saved. It starts if you allow notifications.")
            } else {
                Text("No daily reminder. You can turn one on in Settings.")
            }
        }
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

// MARK: - Reminder answer

extension OnboardingModel {
    /// `true` while the reader's yes can still become a daily reminder: iOS has
    /// not answered yet, or it said yes. After Don't Allow the answer handed on
    /// is "no reminder", so the shelf may not call it saved.
    var expectsDailyReminder: Bool {
        let refused = promptCoordinator.systemAuthorizationGranted == false
        return (notificationPrePromptDecision == .accepted && !refused) || notificationsAuthorized == true
    }
}

// MARK: - Rows

/// The chosen topics as wrapping chips.
private struct FirstShelfTopicRow: View {
    let topics: [InterestCategory]

    /// Two per row, in catalogue order.
    private var rows: [[InterestCategory]] {
        stride(from: 0, to: topics.count, by: 2).map { start in
            Array(topics[start..<min(start + 2, topics.count)])
        }
    }

    var body: some View {
        // Eager rows, not a `LazyVGrid`, and that is a correctness fix rather
        // than a preference: inside the shelf's scroll region a `LazyVGrid` does
        // not instantiate what is below the fold, so at an accessibility type
        // size the chips this screen is *about* were missing from the
        // accessibility tree entirely — measured on iPhone 17 / iOS 26.5 at
        // `UICTContentSizeCategoryAccessibilityXXXL`,
        // `onboarding-first-shelf-topic-Psychology` did not exist. A handful of
        // chips is not a list that needs laziness. Fixed columns keep the row
        // deterministic for the snapshot pins and readable at accessibility type
        // sizes, where a single line of chips would clip.
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: .cfSpacing8) {
                    ForEach(row) { topic in
                        chip(topic)
                    }
                    // Keeps a trailing odd chip at one column's width rather
                    // than letting it stretch across the row.
                    if row.count == 1 {
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chip(_ topic: InterestCategory) -> some View {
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

#if DEBUG
#Preview("First shelf — light") {
    OnboardingFlowPreviewContainer(step: .completed)
}

#Preview("First shelf — dark") {
    OnboardingFlowPreviewContainer(step: .completed)
        .preferredColorScheme(.dark)
}
#endif
