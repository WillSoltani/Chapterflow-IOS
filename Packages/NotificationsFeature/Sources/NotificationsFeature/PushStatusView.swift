import SwiftUI
import DesignSystem

/// A settings-row component that displays whether this device is actually set up
/// to receive push notifications for the active account.
///
/// The claim is derived from ``PushDeliverySummary`` — OS permission **and** the
/// backend-acknowledged ``DeviceRegistrationState`` together. A permission grant
/// on its own renders as "Not set up", never as "On".
///
/// - Note: The shipping Settings screen renders this section from
///   `SettingsFeature` (`SettingsView+PushSection.swift`) against the same
///   summary type. This view is the package-local equivalent and is not mounted
///   by the app today.
public struct PushStatusView: View {

    private let permission: NotificationPermissionStatus
    private let registration: DeviceRegistrationState
    private let registrationError: Error?
    private let onOpenSettings: (() -> Void)?
    private let onRetry: (() async -> Void)?

    public init(
        permission: NotificationPermissionStatus,
        registration: DeviceRegistrationState = .unknown,
        registrationError: Error? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onRetry: (() async -> Void)? = nil
    ) {
        self.permission = permission
        self.registration = registration
        self.registrationError = registrationError
        self.onOpenSettings = onOpenSettings
        self.onRetry = onRetry
    }

    private var summary: PushDeliverySummary {
        PushDeliverySummary(permission: permission, registration: registration)
    }

    public var body: some View {
        Section("Push Notifications") {
            HStack(alignment: .firstTextBaseline) {
                Label("Status", systemImage: summary.symbolName)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Text(summary.statusLabel)
                    .font(.cf(.subhead))
                    .foregroundStyle(statusColor)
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

            if summary.showsSystemSettings {
                Button(action: { onOpenSettings?() }) {
                    Label("Enable in Settings", systemImage: "arrow.up.right")
                        .foregroundStyle(Color.cfAccent)
                }
                .accessibilityLabel("Open Settings to enable push notifications")
            }

            if summary.showsRetry, let onRetry {
                Button { Task { await onRetry() } } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                        .foregroundStyle(Color.cfAccent)
                }
                .accessibilityLabel("Try setting up notifications for this device again")
            }

            if let error = registrationError {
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
        }
    }

    // MARK: - Helpers

    private var statusColor: Color {
        if summary.isDelivering { return Color.cfAccent }
        if summary.showsRetry || summary.showsSystemSettings { return Color.cfStateWarning }
        return Color.cfSecondaryLabel
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Acknowledged — light") {
    Form { PushStatusView(permission: .authorized, registration: .registered) }
}

#Preview("Permitted but not acknowledged — light") {
    Form {
        PushStatusView(
            permission: .authorized,
            registration: .failed,
            onRetry: {}
        )
    }
}

#Preview("Denied with error — dark") {
    Form {
        PushStatusView(
            permission: .denied,
            registration: .permissionMissing,
            registrationError: URLError(.notConnectedToInternet),
            onOpenSettings: {}
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("Authority unknown — XXL text") {
    Form { PushStatusView(permission: .authorized, registration: .unknown) }
        .dynamicTypeSize(.accessibility3)
}
#endif
