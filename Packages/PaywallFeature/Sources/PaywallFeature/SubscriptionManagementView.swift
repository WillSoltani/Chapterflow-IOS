import SwiftUI
import StoreKit
import DesignSystem
import CoreKit

// MARK: - SubscriptionManagementView

/// Full subscription management screen.
///
/// Surfaces the user's current plan, billing source, renewal/expiry dates,
/// and auto-renew state. Routes each billing source to the correct management
/// destination:
/// - **Apple** — `.manageSubscriptionsSheet` + in-app refund request.
/// - **Stripe** — one neutral "Manage on the Web" link to the OD-21 account-billing
///   page (`ChapterFlowWebLinks.accountBilling`); no copy asks anyone to pay on the
///   web (OD-11).
/// - **License / Gift / Admin / unknown source** — informational; no self-serve
///   management in-app and no App Store affordance.
///
/// Handles billing-lifecycle states (grace period, billing retry, expired,
/// revoked) with honest messaging and a recovery path (resubscribe in the app, or
/// the App Store's payment settings). Before the server confirms a plan, and after
/// a failed load with nothing honored, it shows "Plan not confirmed" with the load
/// error and Retry, never Free (CL-049). Every state-dependent string lives in
/// ``SubscriptionCopy``. Price-increase consent messages are intercepted and
/// displayed by `SubscriptionManagementModel`.
public struct SubscriptionManagementView: View {

    @State private var model: SubscriptionManagementModel
    @Environment(\.dismiss) private var dismiss
    let onShowPaywall: (() -> Void)?

    public init(model: SubscriptionManagementModel, onShowPaywall: (() -> Void)? = nil) {
        self._model = State(initialValue: model)
        self.onShowPaywall = onShowPaywall
    }

    public var body: some View {
        NavigationStack {
            List {
                planHeaderSection
                planStatusSection
                needsHelpSection
                billingAttentionSection
                detailsSection
                actionsSection
                promoCodeSection
                recoverySection
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .navigationTitle("Subscription")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityLabel("Dismiss subscription management")
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.isLoading {
                        ProgressView().scaleEffect(0.8)
                    }
                }
            }
            .refreshable { await model.refresh() }
            .task { await model.onAppear() }
        }
        #if os(iOS)
        // System sheet: Manage App Store subscriptions
        .manageSubscriptionsSheet(isPresented: $model.showManageSubscriptionsSheet)
        // In-app refund request sheet
        .refundRequestSheet(
            for: model.activeTransactionID ?? 0,
            isPresented: $model.showRefundSheet,
            onDismiss: { @MainActor result in
                model.handleRefundResult(result)
            }
        )
        // System offer-code redemption sheet; resulting transaction is handled
        // by StoreKitService.Transaction.updates and posts to the backend automatically.
        .offerCodeRedemption(isPresented: $model.showOfferCodeRedemption) { _ in }
        #endif
        .alert(refundAlertTitle, isPresented: Binding(
            get: { showRefundAlert },
            set: { if !$0 { model.resetRefundOutcome() } }
        )) {
            Button("OK", role: .cancel) { model.resetRefundOutcome() }
        } message: {
            Text(refundAlertMessage)
        }
    }

    // MARK: - Plan header section

    private var planHeaderSection: some View {
        Section {
            SubscriptionPlanHeaderRow(state: model.detailState)
        }
    }

    // MARK: - Unknown plan / load error (CL-049)

    /// The load error and Retry. Shown while the plan is not confirmed, and after
    /// any failed refresh (the last confirmed state stays on screen above it).
    @ViewBuilder
    private var planStatusSection: some View {
        if model.detailState == .unknown || model.errorMessage != nil {
            Section {
                Text(model.errorMessage ?? SubscriptionCopy.unknownPlanDetail)
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityIdentifier("subscription-plan-status")
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label(SubscriptionCopy.retryLabel, systemImage: "arrow.clockwise")
                        .foregroundStyle(Color.cfAccent)
                }
                .disabled(model.isLoading)
                .accessibilityIdentifier("subscription-plan-retry")
                .accessibilityLabel(SubscriptionCopy.retryAccessibilityLabel)
            }
        }
    }

    // MARK: - Needs help (CL-051 / CL-118)

    @ViewBuilder
    private var needsHelpSection: some View {
        if let needsHelp = model.needsHelp {
            let notice = PaywallNotice.make(.needsHelp(needsHelp.reason))
            Section {
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Label(notice.title, systemImage: "exclamationmark.octagon")
                        .font(.cfHeadline)
                        .foregroundStyle(Color.cfStateDanger)
                    Text(notice.message)
                        .font(.cfFootnote)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("subscription-needs-help")
                Link(destination: needsHelp.supportURL) {
                    Label(PaywallNotice.Action.contactSupport(needsHelp.supportURL).title, systemImage: "questionmark.circle")
                        .foregroundStyle(Color.cfAccent)
                }
            }
        }
    }

    // MARK: - Billing attention banner

    @ViewBuilder
    private var billingAttentionSection: some View {
        if model.detailState.requiresBillingAttention {
            Section {
                SubscriptionBillingAttentionBanner(state: model.detailState) {
                    model.manageAppleSubscription()
                }
            }
        }
    }

    // MARK: - Details section (dates, source details)

    @ViewBuilder
    private var detailsSection: some View {
        // Nothing to detail before a plan is confirmed, or for the server's FREE.
        if model.detailState != .unknown && model.detailState != .free {
            Section("Details") {
                switch model.detailState {
                case .appleActive(_, let renewsAt):
                    dateRow(label: "Renews", date: renewsAt)
                    autoRenewRow(autoRenews: true)
                case .applyCancelling(_, let expiresAt):
                    dateRow(label: "Cancels", date: expiresAt, tint: .orange)
                    autoRenewRow(autoRenews: false)
                case .appleGracePeriod(_, let expiresAt):
                    dateRow(label: "Grace period ends", date: expiresAt, tint: .orange)
                    autoRenewRow(autoRenews: true)
                case .appleBillingRetry(let pid):
                    sourceRow(source: .apple, detail: pid.isEmpty ? nil : pid)
                case .appleExpired(let pid):
                    sourceRow(source: .apple, detail: pid.isEmpty ? nil : pid)
                case .appleRevoked, .applePending:
                    sourceRow(source: .apple)
                case .stripeActive(let renewsAt, let cancels):
                    dateRow(label: cancels ? "Cancels" : "Renews", date: renewsAt, tint: cancels ? .orange : nil)
                    autoRenewRow(autoRenews: !cancels)
                case .stripePastDue(let renewsAt):
                    dateRow(label: "Billing paused since", date: renewsAt, tint: .red)
                case .licenseActive(let key, let expiresAt):
                    if let key {
                        LabeledContent("License Key", value: key)
                            .font(.cfBody)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("License key: \(key)")
                    }
                    dateRow(label: "Expires", date: expiresAt)
                case .giftActive(let expiresAt):
                    dateRow(label: "Gift expires", date: expiresAt)
                case .adminOrOther(_, let expiresAt):
                    sourceRow(source: model.detailState.proSourceKind)
                    dateRow(label: "Expires", date: expiresAt)
                case .free, .unknown:
                    EmptyView()
                }
            }
        }
    }

    // MARK: - Actions section

    @ViewBuilder
    private var actionsSection: some View {
        Section {
            switch model.detailState {
            case .appleActive, .appleGracePeriod, .appleBillingRetry, .applePending:
                manageAppleButton
                if model.activeTransactionID != nil {
                    requestRefundButton
                }
            case .applyCancelling:
                manageAppleButton
                resubscribeButton
                if model.activeTransactionID != nil {
                    requestRefundButton
                }
            case .appleExpired, .appleRevoked:
                resubscribeButton
            case .stripeActive, .stripePastDue:
                webBillingLink
            case .licenseActive:
                manageLicenseInfo
            case .giftActive, .adminOrOther, .free, .unknown:
                EmptyView()
            }
        }
    }

    // MARK: - Promo code section

    /// "Redeem Promo Code" entry point shown for all Apple users.
    ///
    /// Offer code redemption is available to both free and paying Apple users —
    /// a code may grant or extend Pro access. Non-Apple users (Stripe, license, gift)
    /// manage codes via the web app so this section is hidden for them.
    @ViewBuilder
    private var promoCodeSection: some View {
        switch model.detailState.proSourceKind {
        case .apple:
            Section {
                Button {
                    model.redeemOfferCode()
                } label: {
                    Label("Redeem Promo Code", systemImage: "tag")
                        .foregroundStyle(Color.cfAccent)
                }
                .accessibilityLabel("Redeem a promotional offer code")
                .accessibilityHint("Opens the App Store offer code redemption sheet")
            }
        default:
            EmptyView()
        }
    }

    // MARK: - Recovery section (for expired/revoked)

    @ViewBuilder
    private var recoverySection: some View {
        if let message = SubscriptionCopy.recoveryMessage(model.detailState) {
            Section {
                Text(message)
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
            }
        }
    }

    // MARK: - Reusable row helpers

    @ViewBuilder
    private func dateRow(label: String, date: Date?, tint: Color? = nil) -> some View {
        if let date {
            HStack {
                Text(label)
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                Text(date, style: .date)
                    .foregroundStyle(tint ?? Color.cfSecondaryLabel)
            }
            .font(.cfBody)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(label): \(date.formatted(date: .long, time: .omitted))")
        }
    }

    private func autoRenewRow(autoRenews: Bool) -> some View {
        HStack {
            Text("Auto-Renew")
                .foregroundStyle(Color.cfLabel)
            Spacer()
            Text(autoRenews ? "On" : "Off")
                .foregroundStyle(autoRenews ? Color.cfAccent : Color.orange)
        }
        .font(.cfBody)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Auto-renew: \(autoRenews ? "on" : "off")")
    }

    private func sourceRow(source: ProSourceKind, detail: String? = nil) -> some View {
        HStack {
            Text("Source")
                .foregroundStyle(Color.cfLabel)
            Spacer()
            Text(detail ?? source.displayName)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .font(.cfBody)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Subscription source: \(source.displayName)")
    }

    // MARK: - Action buttons

    private var manageAppleButton: some View {
        Button {
            model.manageAppleSubscription()
        } label: {
            HStack {
                Label("Manage Subscription", systemImage: "creditcard")
                    .foregroundStyle(Color.cfAccent)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Manage subscription in the App Store")
        .accessibilityHint("Opens App Store subscription management")
    }

    private var resubscribeButton: some View {
        Button {
            dismiss()
            onShowPaywall?()
        } label: {
            Label("Resubscribe to Pro", systemImage: "crown")
                .foregroundStyle(Color.cfAccent)
        }
        .accessibilityLabel("Resubscribe to ChapterFlow Pro")
        .accessibilityHint("Opens the subscription screen")
    }

    private var requestRefundButton: some View {
        Button {
            model.requestRefund()
        } label: {
            Label("Request a Refund", systemImage: "arrow.uturn.backward.circle")
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .accessibilityLabel("Request a refund for your subscription")
        .accessibilityHint("Opens an Apple refund request")
    }

    /// The Stripe-only account-billing link (CL-048, invariant 17).
    @ViewBuilder
    private var webBillingLink: some View {
        if let url = SubscriptionManagementLinks.webBillingURL(for: model.detailState) {
            Link(destination: url) {
                HStack {
                    Label(SubscriptionCopy.webBillingLabel, systemImage: "globe")
                        .foregroundStyle(Color.cfAccent)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
            }
            .accessibilityLabel(SubscriptionCopy.webBillingAccessibilityLabel)
        }
    }

    private var manageLicenseInfo: some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Label(SubscriptionCopy.licenseTitle, systemImage: "key.horizontal")
                .font(.cfHeadline)
                .foregroundStyle(Color.cfLabel)
            Text(SubscriptionCopy.licenseMessage)
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .padding(.vertical, .cfSpacing4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(SubscriptionCopy.licenseAccessibilityLabel)
    }

    // MARK: - Refund alert

    private var showRefundAlert: Bool {
        switch model.refundOutcome {
        case .success, .failed: return true
        case .idle, .userCancelled: return false
        }
    }

    private var refundAlertTitle: String {
        if case .success = model.refundOutcome { return "Refund Requested" }
        return "Refund Unavailable"
    }

    private var refundAlertMessage: String {
        switch model.refundOutcome {
        case .success:
            return "Your refund request has been submitted. Apple will email you with the outcome."
        case .failed(let msg):
            return msg
        case .idle, .userCancelled:
            return ""
        }
    }
}

// MARK: - Plan Header Row

struct SubscriptionPlanHeaderRow: View {
    let state: SubscriptionDetailState

    var body: some View {
        HStack(spacing: .cfSpacing12) {
            // Source icon
            Image(systemName: iconName)
                .font(.system(size: 28))
                .foregroundStyle(iconColor)
                .frame(width: .cfIconLarge, height: .cfIconLarge)
                .background(iconColor.opacity(0.1), in: RoundedRectangle(cornerRadius: .cfRadius12))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(SubscriptionCopy.planLabel(state))
                    .font(.cfTitle3.weight(.semibold))
                    .foregroundStyle(Color.cfLabel)

                Text(SubscriptionCopy.sourceLabel(state))
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)
            }

            Spacer()

            // Status chip
            Text(SubscriptionCopy.statusChipLabel(state))
                .font(.cfCaption.weight(.semibold))
                .foregroundStyle(statusChipForeground)
                .padding(.horizontal, .cfSpacing8)
                .padding(.vertical, .cfSpacing4)
                .background(statusChipForeground.opacity(0.12), in: Capsule())
        }
        .padding(.vertical, .cfSpacing4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(SubscriptionCopy.headerAccessibilityLabel(state))
    }

    private var iconName: String {
        switch state {
        case .appleActive, .applyCancelling, .appleGracePeriod,
             .appleBillingRetry, .applePending:
            return "apple.logo"
        case .appleExpired, .appleRevoked:
            return "xmark.circle"
        case .stripeActive, .stripePastDue:
            return "globe"
        case .licenseActive:
            return "key.horizontal"
        case .giftActive:
            return "gift"
        case .adminOrOther:
            return "shield.lefthalf.filled"
        case .free:
            return "books.vertical"
        case .unknown:
            return "questionmark.circle"
        }
    }

    private var iconColor: Color {
        switch state {
        case .appleGracePeriod, .appleBillingRetry, .stripePastDue: return Color.cfStateWarning
        case .appleExpired, .appleRevoked, .free, .unknown: return Color.cfSecondaryLabel
        default: return Color.cfAccent
        }
    }

    private var statusChipForeground: Color {
        switch state {
        case .appleGracePeriod, .appleBillingRetry, .stripePastDue: return Color.cfStateWarning
        case .appleExpired, .appleRevoked, .free, .unknown: return Color.cfSecondaryLabel
        case .applyCancelling, .stripeActive(_, true): return Color.cfStateWarning
        default: return Color.cfAccent
        }
    }
}

// MARK: - Billing Attention Banner

struct SubscriptionBillingAttentionBanner: View {
    let state: SubscriptionDetailState
    let onManage: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(bannerColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(SubscriptionCopy.bannerTitle(state))
                    .font(.cfHeadline)
                    .foregroundStyle(Color.cfLabel)
                Text(SubscriptionCopy.bannerMessage(state))
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)

                if SubscriptionCopy.bannerOffersAppStorePayment(state) {
                    Button(action: onManage) {
                        Text(SubscriptionCopy.appStorePaymentLabel)
                            .font(.cfFootnote.weight(.semibold))
                            .foregroundStyle(bannerColor)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, .cfSpacing4)
                    .accessibilityLabel(SubscriptionCopy.appStorePaymentAccessibilityLabel)
                }
            }
        }
        .padding(.vertical, .cfSpacing4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(SubscriptionCopy.bannerAccessibilityLabel(state))
    }

    private var iconName: String {
        switch state {
        case .appleGracePeriod:  return "exclamationmark.triangle.fill"
        case .appleBillingRetry: return "creditcard.trianglebadge.exclamationmark"
        case .stripePastDue:     return "exclamationmark.triangle.fill"
        default:                 return "exclamationmark.circle"
        }
    }

    private var bannerColor: Color {
        switch state {
        case .appleBillingRetry: return Color.cfStateDanger
        default: return Color.cfStateWarning
        }
    }
}
