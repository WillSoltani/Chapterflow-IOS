import SwiftUI
import DesignSystem
import NotificationsFeature
import SyncEngine

// MARK: - Plan state

/// What the server has said about the account's plan, as Settings may show it
/// (CL-049, W2-PAYWALL invariant 6). `AppFeature` maps
/// `EntitlementService.planAuthority` onto it; an honored cached server answer
/// counts as the server's answer.
public enum SettingsPlanState: Sendable, Equatable {
    /// The server has not confirmed a plan (before the first answer, after a
    /// failed load with nothing honored, or with the offline lease expired).
    /// Renders "couldn't confirm" with Retry: never the Free chip or Upgrade.
    case unknown
    /// The server said FREE.
    case free(remainingFreeStarts: Int)
    /// The server said PRO. `isActive` is false for a past-due or otherwise
    /// non-active Pro, which shows a needs-attention row instead of renewal dates.
    case pro(isActive: Bool, currentPeriodEnd: Date?, cancelAtPeriodEnd: Bool?)
}

/// One row of the Settings subscription section, in display order.
enum SettingsSubscriptionRow: Equatable {
    /// The plan row and its chip text.
    case plan(chip: String)
    /// The plan is not confirmed: an explanation, followed by ``retry``.
    case planUnconfirmed
    /// Re-reads the plan from the server.
    case retry
    /// The server's period end (renewal or cancellation).
    case periodEnd(Date, cancelling: Bool)
    /// A Pro the server reports as not active.
    case planNeedsAttention
    /// Opens the Subscription screen.
    case manage
    case freeStarts(Int)
    case upgrade
}

// MARK: - Copy

enum SettingsSubscriptionCopy {
    static let proChip = String(localized: "Pro")
    static let freeChip = String(localized: "Free")
    static let unknownChip = String(localized: "Not confirmed")
    static let unconfirmedMessage = String(localized: "We couldn't confirm your plan. Check your connection and try again.")
    static let retryLabel = String(localized: "Try Again")
    static let retryAccessibilityLabel = String(localized: "Try confirming your plan again")
    static let needsAttentionMessage = String(localized: "Your plan needs attention. Open Manage Subscription for details.")
}

extension SettingsView {

    // MARK: - Test and preview initializer

    /// Kept for tests and previews, which describe a server answer with a Bool.
    /// Production passes ``SettingsPlanState`` explicitly through
    /// `init(planState:onRetryPlan:...)`, so this default can never render an
    /// unconfirmed plan as Free in the app.
    public init(
        isPro: Bool = false,
        remainingFreeStarts: Int = 0,
        currentPeriodEnd: Date? = nil,
        cancelAtPeriodEnd: Bool? = nil,
        onShowPaywall: (() -> Void)? = nil,
        onManageSubscription: (() -> Void)? = nil,
        pushStatus: NotificationPermissionStatus? = nil,
        pushRegistrationState: DeviceRegistrationState = .unknown,
        pushRegistrationError: Error? = nil,
        onManagePushSettings: (() -> Void)? = nil,
        onRetryPushRegistration: (() async -> Void)? = nil,
        onShowPrivacySettings: (() -> Void)? = nil,
        onShowBlockedPeople: (() -> Void)? = nil,
        capturesWaitingCount: Int? = nil,
        onShowCaptures: (() -> Void)? = nil,
        notificationSettingsModel: NotificationSettingsModel? = nil,
        settingsModel: SettingsModel? = nil,
        syncStatus: SyncStatus? = nil,
        userEmail: String? = nil,
        onSignOut: (() async -> Void)? = nil
    ) {
        self.init(
            planState: isPro
                ? .pro(isActive: true, currentPeriodEnd: currentPeriodEnd, cancelAtPeriodEnd: cancelAtPeriodEnd)
                : .free(remainingFreeStarts: remainingFreeStarts),
            onRetryPlan: nil,
            onShowPaywall: onShowPaywall,
            onManageSubscription: onManageSubscription,
            pushStatus: pushStatus,
            pushRegistrationState: pushRegistrationState,
            pushRegistrationError: pushRegistrationError,
            onManagePushSettings: onManagePushSettings,
            onRetryPushRegistration: onRetryPushRegistration,
            onShowPrivacySettings: onShowPrivacySettings,
            onShowBlockedPeople: onShowBlockedPeople,
            capturesWaitingCount: capturesWaitingCount,
            onShowCaptures: onShowCaptures,
            notificationSettingsModel: notificationSettingsModel,
            settingsModel: settingsModel,
            syncStatus: syncStatus,
            userEmail: userEmail,
            onSignOut: onSignOut
        )
    }

    // MARK: - Row mapping

    /// The rows the subscription section shows for a plan state. Free chip,
    /// free-starts and Upgrade appear only when the server said FREE.
    static func subscriptionRows(for state: SettingsPlanState) -> [SettingsSubscriptionRow] {
        switch state {
        case .unknown:
            return [.plan(chip: SettingsSubscriptionCopy.unknownChip), .planUnconfirmed, .retry]
        case .free(let remainingFreeStarts):
            var rows: [SettingsSubscriptionRow] = [.plan(chip: SettingsSubscriptionCopy.freeChip)]
            if remainingFreeStarts > 0 { rows.append(.freeStarts(remainingFreeStarts)) }
            rows.append(.upgrade)
            return rows
        case .pro(let isActive, let currentPeriodEnd, let cancelAtPeriodEnd):
            var rows: [SettingsSubscriptionRow] = [.plan(chip: SettingsSubscriptionCopy.proChip)]
            if !isActive {
                rows.append(.planNeedsAttention)
            } else if let currentPeriodEnd {
                rows.append(.periodEnd(currentPeriodEnd, cancelling: cancelAtPeriodEnd == true))
            }
            rows.append(.manage)
            return rows
        }
    }

    /// What the Retry row does: asks the host to re-read the plan.
    func retryPlan() {
        onRetryPlan?()
    }

    // MARK: - Subscription section

    var subscriptionSection: some View {
        Section("Subscription") {
            ForEach(Array(Self.subscriptionRows(for: planState).enumerated()), id: \.offset) { _, row in
                subscriptionRow(row)
            }
        }
    }

    @ViewBuilder
    private func subscriptionRow(_ row: SettingsSubscriptionRow) -> some View {
        switch row {
        case .plan(let chip):
            planRow(chip: chip)
        case .planUnconfirmed:
            Text(SettingsSubscriptionCopy.unconfirmedMessage)
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityIdentifier("settings-plan-unconfirmed")
        case .retry:
            Button {
                retryPlan()
            } label: {
                Label(SettingsSubscriptionCopy.retryLabel, systemImage: "arrow.clockwise")
                    .foregroundStyle(Color.cfAccent)
            }
            .accessibilityIdentifier("settings-plan-retry")
            .accessibilityLabel(SettingsSubscriptionCopy.retryAccessibilityLabel)
        case .periodEnd(let date, let cancelling):
            periodEndRow(date: date, cancelling: cancelling)
        case .planNeedsAttention:
            Text(SettingsSubscriptionCopy.needsAttentionMessage)
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfStateWarning)
        case .manage:
            manageSubscriptionRow
        case .freeStarts(let count):
            freeStartsRow(count)
        case .upgrade:
            upgradeRow
        }
    }

    private func planRow(chip: String) -> some View {
        let isPro = chip == SettingsSubscriptionCopy.proChip
        return HStack {
            Text("Plan")
                .foregroundStyle(Color.cfLabel)
            Spacer()
            Text(chip)
                .font(.cfSubheadline.weight(isPro ? .semibold : .regular))
                .foregroundStyle(isPro ? Color.cfAccent : Color.cfSecondaryLabel)
                .padding(.horizontal, .cfSpacing8)
                .padding(.vertical, 3)
                .background(Capsule().fill(isPro ? Color.cfAccent.opacity(0.12) : Color.cfSecondaryFill))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Subscription plan: \(chip)")
    }

    private func periodEndRow(date: Date, cancelling: Bool) -> some View {
        HStack {
            Text(cancelling ? "Cancels" : "Renews")
                .foregroundStyle(Color.cfSecondaryLabel)
            Spacer()
            Text(date, style: .date)
                .foregroundStyle(cancelling ? Color.orange : Color.cfSecondaryLabel)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            cancelling
                ? "Subscription cancels on \(date.formatted(date: .long, time: .omitted))"
                : "Subscription renews on \(date.formatted(date: .long, time: .omitted))"
        )
    }

    private var manageSubscriptionRow: some View {
        Button {
            onManageSubscription?()
        } label: {
            Label("Manage Subscription", systemImage: "creditcard")
                .foregroundStyle(Color.cfAccent)
        }
        .accessibilityLabel("Manage your subscription")
        .accessibilityHint("Opens your subscription details")
    }

    private func freeStartsRow(_ remainingFreeStarts: Int) -> some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "books.vertical")
                .foregroundStyle(Color.cfSecondaryLabel)
            Text(remainingFreeStarts == 1
                 ? "1 free book start remaining"
                 : "\(remainingFreeStarts) free book starts remaining")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(remainingFreeStarts) free book \(remainingFreeStarts == 1 ? "start" : "starts") remaining"
        )
    }

    private var upgradeRow: some View {
        Button {
            onShowPaywall?()
        } label: {
            HStack {
                Label("Upgrade to ChapterFlow Pro", systemImage: "crown")
                    .foregroundStyle(Color.cfAccent)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-upgrade-to-pro")
        .accessibilityLabel("Upgrade to ChapterFlow Pro")
        .accessibilityHint("Opens the subscription upgrade screen")
    }
}
