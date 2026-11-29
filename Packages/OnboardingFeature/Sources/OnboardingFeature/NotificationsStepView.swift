import SwiftUI
import DesignSystem

// MARK: - Streak setup: the notification pre-prompt

/// Streak setup, and the only place ChapterFlow asks about notifications.
///
/// ### Why this screen is a pre-prompt (WP-ONB-03 acceptance 3)
///
/// `UNUserNotificationCenter.requestAuthorization` can be answered once per
/// install. A "Don't Allow" there is final from inside the app. So the product
/// ask lives here — right after the user has chosen a daily goal and a reminder
/// time, where the request has an obvious reason — and the system dialog is
/// spent only on someone who has already said yes. Declining here spends
/// nothing: ``NotificationPromptCoordinator`` owns that rule and
/// `NotificationPrePromptTests` asserts it against the coordinator rather than
/// against this view, because a view's branch is not a guarantee.
///
/// ### What this screen may promise (WP-ONB-02, AGENTS §3)
///
/// The answer collected here is real: it reaches ``OnboardingReminderSink`` →
/// `NotificationSettingsModel`, which persists `readingReminderTime` /
/// `readingReminderEnabled`, syncs them to the account, and shows them on the
/// Notification Settings screen.
///
/// What the app cannot currently do is *deliver*.
/// `LocalNotificationScheduler.scheduleReadingReminder` is reachable only via
/// `reschedule(input:)`, which has no production caller — the P9.3 wiring note
/// in `NotificationsFeature.swift` is an unexecuted instruction — so no daily
/// `UNCalendarNotificationTrigger` is created on any current path. The copy
/// below therefore describes the preference write it performs and says plainly
/// that delivery is not switched on yet.
struct NotificationsStepView: View {
    @Bindable var model: OnboardingModel

    var body: some View {
        // Scrolls only when it does not fit, with both answers pinned below the
        // scroll region and the `Spacer`s outside the candidate — see
        // ``FirstShelfView`` for why that placement is load-bearing. A decline
        // the user cannot reach is not a choice, and the one-shot system dialog
        // is what sits behind the other button.
        VStack(spacing: 0) {
            Spacer(minLength: .cfSpacing64)

            ViewThatFits(in: .vertical) {
                explanation
                ScrollView { explanation }
            }

            Spacer(minLength: .cfSpacing32)

            actions
                .padding(.horizontal, .cfSpacing24)
                .padding(.bottom, .cfSpacing40)
        }
        .onboardingBack(model)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding-streak-preprompt")
    }

    /// The scrolling region: what the pre-prompt is asking for, and why.
    private var explanation: some View {
        VStack(spacing: .cfSpacing32) {
            heroSection

            benefitsList
        }
    }

    // MARK: Sections

    private var heroSection: some View {
        VStack(spacing: .cfSpacing24) {
            ZStack {
                Circle()
                    .fill(Color.cfAccent.opacity(0.1))
                    .frame(width: 100, height: 100)

                Image(systemName: "bell.badge")
                    .font(.cf(.titleXL))
                    .fontWeight(.light)
                    .foregroundStyle(Color.cfAccent)
            }
            .accessibilityHidden(true)

            VStack(spacing: .cfSpacing12) {
                Text("Keep your streak")
                    .cfTextStyle(.titleXL)
                    .accessibilityAddTraits(.isHeader)

                Text("Want a daily nudge at the time you just picked?")
                    .cfTextStyle(.body)
                    .foregroundStyle(Color.cfContentSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, .cfSpacing32)
    }

    private var benefitsList: some View {
        VStack(alignment: .leading, spacing: .cfSpacing16) {
            NotificationBenefit(
                icon: "clock",
                title: "Your time, saved",
                subtitle: "The time you pick becomes your reading-reminder setting."
            )
            NotificationBenefit(
                icon: "arrow.triangle.2.circlepath",
                title: "On every device",
                subtitle: "It syncs with your account, so it follows you."
            )
            NotificationBenefit(
                icon: "lock.slash",
                title: "Always your choice",
                subtitle: "Change or disable notifications any time in Settings."
            )

            // Says exactly what the app can do with this answer today. The
            // scheduler that would fire the reminder has no production caller
            // yet, so claiming a daily notification here would be a promise the
            // app cannot keep.
            Text("Daily reminders aren't sending yet — your time is saved and ready for them.")
                .cfTextStyle(.footnote)
                .foregroundStyle(Color.cfContentSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, .cfSpacing32)
    }

    private var actions: some View {
        VStack(spacing: .cfSpacing12) {
            Button {
                model.acceptNotificationPrePrompt()
            } label: {
                Text("Yes, Remind Me").frame(maxWidth: .infinity)
            }
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .accessibilityIdentifier("onboarding-preprompt-accept")
            .accessibilityLabel("Yes, remind me — iOS will ask for permission next")

            // Declining is truthful about its cost — no daily reminder — and
            // about what it does not cost: iOS is not asked, so the permission
            // is still there to grant later from Settings.
            Button {
                model.declineNotificationPrePrompt()
            } label: {
                Text("Not Now — No Daily Reminder")
                    .cfTextStyle(.footnote)
                    .foregroundStyle(Color.cfContentSecondary)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityIdentifier("onboarding-preprompt-decline")
            .accessibilityLabel("Not now. Finish setup without a daily reminder.")
            .accessibilityHint("You can turn reminders on later in Settings.")
        }
    }
}

// MARK: - Benefit row

private struct NotificationBenefit: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        HStack(spacing: .cfSpacing16) {
            Image(systemName: icon)
                .foregroundStyle(Color.cfAccent)
                .frame(width: .cfIconMedium)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(title)
                    .cfTextStyle(.headline)
                Text(subtitle)
                    .cfTextStyle(.footnote)
                    .foregroundStyle(Color.cfContentSecondary)
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Streak pre-prompt — light") {
    OnboardingFlowPreviewContainer(step: .notifications)
}

#Preview("Streak pre-prompt — dark") {
    OnboardingFlowPreviewContainer(step: .notifications)
        .preferredColorScheme(.dark)
}

#Preview("Streak pre-prompt — XXL type") {
    OnboardingFlowPreviewContainer(step: .notifications)
        .dynamicTypeSize(.accessibility3)
}
#endif
