import SwiftUI
import DesignSystem
import NotificationsFeature

// MARK: - Push notification section helpers

extension SettingsView {

    @ViewBuilder
    var pushSection: some View {
        if let status = pushStatus {
            let summary = pushDeliverySummary(status)
            Section("Notifications") {
                HStack(alignment: .firstTextBaseline) {
                    Label("Status", systemImage: summary.symbolName)
                        .foregroundStyle(Color.cfLabel)
                    Spacer()
                    Text(summary.statusLabel)
                        .font(.cf(.subhead))
                        .foregroundStyle(pushStatusColor(summary))
                        .multilineTextAlignment(.trailing)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(summary.accessibilityLabel)

                if let detail = summary.detail {
                    Text(detail)
                        .font(.cf(.footnote))
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .accessibilityHidden(true)
                }

                if summary.showsTurnOn, let model = notificationSettingsModel {
                    Button { Task { await model.requestPermission() } } label: {
                        Label("Turn On Notifications", systemImage: "bell.badge")
                            .foregroundStyle(Color.cfAccent)
                            .cfTapTarget()
                    }
                    .accessibilityLabel("Turn On Notifications")
                }

                if summary.showsSystemSettings {
                    Button(action: { onManagePushSettings?() }) {
                        Label("Enable in Settings", systemImage: "arrow.up.right")
                            .foregroundStyle(Color.cfAccent)
                    }
                    .accessibilityLabel("Open iOS Settings to enable push notifications")
                }

                if summary.showsRetry, let retry = onRetryPushRegistration {
                    Button { Task { await retry() } } label: {
                        Label("Try Again", systemImage: "arrow.clockwise")
                            .foregroundStyle(Color.cfAccent)
                    }
                    .accessibilityLabel("Try setting up notifications for this device again")
                }

                if let error = pushRegistrationError {
                    HStack(spacing: .cfSpacing8) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(Color.cfStateWarning)
                            .accessibilityHidden(true)
                        Text(error.localizedDescription)
                            .font(.cf(.footnote))
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Registration error: \(error.localizedDescription)")
                }

                if let notifModel = notificationSettingsModel {
                    NavigationLink {
                        NotificationSettingsView(model: notifModel)
                    } label: {
                        Label("Notification Preferences", systemImage: "bell.and.waves.left.and.right")
                            .foregroundStyle(Color.cfLabel)
                    }
                    .accessibilityLabel("Open notification preferences")
                    .accessibilityHint("Manage reminders, digests, and alert types")
                }
            }
        }
    }

    /// The single derivation of the delivery claim: OS permission, the
    /// backend-acknowledged registration state AND the account's push switch,
    /// never permission alone.
    func pushDeliverySummary(_ status: NotificationPermissionStatus) -> PushDeliverySummary {
        PushDeliverySummary(
            permission: status,
            registration: pushRegistrationState,
            accountPush: notificationSettingsModel?.accountPushSwitch ?? .unknown
        )
    }

    func pushStatusColor(_ summary: PushDeliverySummary) -> Color {
        if summary.isDelivering { return Color.cfAccent }
        if summary.showsRetry || summary.showsSystemSettings { return Color.cfStateWarning }
        return Color.cfSecondaryLabel
    }
}

// MARK: - Share sheet wrapper

#if os(iOS)
import UIKit

/// Wraps `UIActivityViewController` so SwiftUI can present a share sheet.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
