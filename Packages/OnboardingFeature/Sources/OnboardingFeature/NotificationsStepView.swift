import SwiftUI
import DesignSystem

// MARK: - Notifications step

/// ### What this step may promise (WP-ONB-02, AGENTS §3)
///
/// The answer collected here is real: it reaches
/// ``OnboardingReminderSink`` → `NotificationSettingsModel`, which persists
/// `readingReminderTime` / `readingReminderEnabled`, syncs them to the account,
/// and shows them on the Notification Settings screen. Tapping the primary
/// button really does request iOS notification authorization.
///
/// What the app cannot currently do is *deliver*.
/// `LocalNotificationScheduler.scheduleReadingReminder` is reachable only via
/// `reschedule(input:)`, which has no production caller — the P9.3 wiring note
/// in `NotificationsFeature.swift` is an unexecuted instruction — so no daily
/// `UNCalendarNotificationTrigger` is created on any current path.
///
/// The copy below therefore describes the preference write it performs and says
/// plainly that delivery is not switched on yet, the same standard
/// ``ReadingPrefsStepView`` applies to the reading-order answer. It previously
/// claimed "we'll remind you before midnight" and "We remind you at the time you
/// chose", neither of which the app can keep.
struct NotificationsStepView: View {
    @Bindable var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: .cfSpacing64)

            heroSection

            Spacer()

            benefitsList

            Spacer()

            actions
                .padding(.horizontal, .cfSpacing24)
                .padding(.bottom, .cfSpacing40)
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Sections

    private var heroSection: some View {
        VStack(spacing: .cfSpacing24) {
            ZStack {
                Circle()
                    .fill(Color.cfAccent.opacity(0.1))
                    .frame(width: 100, height: 100)

                Image(systemName: "bell.badge.fill")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(Color.cfAccent)
            }
            .accessibilityHidden(true)

            VStack(spacing: .cfSpacing12) {
                Text("Stay on track")
                    .font(.cfLargeTitle)
                    .accessibilityAddTraits(.isHeader)

                Text("Pick the time you want to read each day\nand we'll save it as your reminder.")
                    .font(.cfBody)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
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
                .font(.cfFootnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, .cfSpacing32)
    }

    private var actions: some View {
        VStack(spacing: .cfSpacing12) {
            Button {
                Task { await model.requestNotificationsAndAdvance() }
            } label: {
                Label("Enable Reminders", systemImage: "bell.badge")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .accessibilityLabel(
                "Enable Reminders — allow notifications and save your daily reading time"
            )

            // Skipping is truthful about its cost: no daily reminder is
            // scheduled, and the flow says where to change that later.
            Button {
                Task { await model.skip() }
            } label: {
                Text("Not Now — No Daily Reminder")
                    .font(.cf(.footnote))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Not now. Finish setup without a daily reminder.")
            .accessibilityHint("You can turn reminders on later in Settings.")
        }
    }
}

// MARK: - Benefit row

private struct NotificationBenefit: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: .cfSpacing16) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.cfAccent)
                .frame(width: .cfIconMedium)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(title)
                    .font(.cfHeadline)
                Text(subtitle)
                    .font(.cfFootnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Previews

#Preview("Notifications — light") {
    OnboardingFlowPreviewContainer(step: .notifications)
}

#Preview("Notifications — dark") {
    OnboardingFlowPreviewContainer(step: .notifications)
        .preferredColorScheme(.dark)
}

#Preview("Notifications — XXL type") {
    OnboardingFlowPreviewContainer(step: .notifications)
        .dynamicTypeSize(.accessibility3)
}
