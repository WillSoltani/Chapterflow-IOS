import Foundation
import CoreKit

// MARK: - Purchase state

/// The in-flight state of a purchase initiated from the paywall.
public enum PurchaseState: Sendable, Equatable {
    case idle
    case purchasing
    case restoring
    /// A deferred purchase (Ask-to-Buy) is waiting for parental approval.
    case pendingApproval
    /// The App Store completed the purchase and ChapterFlow's server answered the
    /// verify call, but the server has not confirmed Pro for this account yet (the
    /// verify reply confirmed no Pro and the follow-up entitlement read did not
    /// either, or that read failed). Honest and non-celebratory: never "failed",
    /// never "success" (W2-PAYWALL invariant 3).
    case awaitingConfirmation
    /// The server confirmed Pro for this account — show celebration before dismissing.
    case success(productID: String)
    case failed(String)  // localizedDescription

    /// Network work is in flight (a purchase or a restore). Deliberately `false`
    /// for `.pendingApproval`: nothing is in flight while a parent decides.
    public var isInProgress: Bool {
        switch self {
        case .purchasing, .restoring: return true
        default: return false
        }
    }

    /// `true` while a new purchase must not be started from the paywall: work is
    /// in flight, an Ask-to-Buy request is waiting for approval, or a completed App
    /// Store purchase is waiting for the server's confirmation (CL-117). Separate
    /// from ``isInProgress`` so that predicate keeps its meaning.
    public var disablesPurchaseCTAs: Bool {
        switch self {
        case .purchasing, .restoring, .pendingApproval, .awaitingConfirmation, .success:
            return true
        case .idle, .failed:
            return false
        }
    }
}

// MARK: - Restore outcome

/// What the last Restore Purchases ended in (CL-052, invariant 5). Every restore
/// that the user did not cancel ends in exactly one of these, and each one is
/// rendered; a restore never returns silently to "Restore Purchases".
public enum PaywallRestoreOutcome: Sendable, Equatable {
    /// The server confirmed Pro for this account.
    case restored
    /// StoreKit reported no entitling transaction for this Apple Account.
    case nothingToRestore
    /// A purchase was found but the server did not confirm Pro on this attempt.
    case foundButNotConfirmed
    /// The server will never accept the purchase that was found.
    case needsHelp(PermanentRejectionReason)
    /// `AppStore.sync()` failed.
    case failed(String)
}

// MARK: - Needs help

/// A purchase the server will never accept (or a family-shared one the app never
/// posts), shown on the paywall with its reason category and the support page
/// (CL-051 / CL-118, invariant 13).
public struct PurchaseNeedsHelp: Sendable, Equatable {
    public let reason: PermanentRejectionReason

    public init(reason: PermanentRejectionReason) {
        self.reason = reason
    }

    /// The OD-21 support page (also the OD-18 support stand-in).
    public var supportURL: URL { ChapterFlowWebLinks.support }
}

// MARK: - Notices

/// One visible paywall notice. The paywall renders ``PaywallModel/notices`` as
/// banners; the copy lives here, in one table, so tests can enumerate every
/// string the paywall can show for a purchase, restore or needs-help state.
public struct PaywallNotice: Sendable, Equatable, Identifiable {

    public enum Kind: Sendable, Equatable {
        case pendingApproval
        case purchaseNotConfirmed
        case restoreNothingFound
        case restoreNotConfirmed
        case restoreFailed
        case needsHelp(PermanentRejectionReason)
    }

    public enum Tone: Sendable, Equatable {
        case warning
        case danger
    }

    /// A visible button under the notice.
    public enum Action: Sendable, Equatable {
        /// Re-reads the server entitlement (`PaywallModel.checkPurchaseConfirmation()`).
        case checkAgain
        /// Runs Restore Purchases again.
        case retryRestore
        /// Opens the support page.
        case contactSupport(URL)

        public var title: String {
            switch self {
            case .checkAgain: return String(localized: "Check Again")
            case .retryRestore: return String(localized: "Try Again")
            case .contactSupport: return String(localized: "Contact Support")
            }
        }
    }

    public let kind: Kind
    public let tone: Tone
    public let title: String
    public let message: String
    public let action: Action?

    public var id: String {
        switch kind {
        case .pendingApproval: return "pending-approval"
        case .purchaseNotConfirmed: return "purchase-not-confirmed"
        case .restoreNothingFound: return "restore-nothing-found"
        case .restoreNotConfirmed: return "restore-not-confirmed"
        case .restoreFailed: return "restore-failed"
        case .needsHelp(let reason): return "needs-help-\(reason.rawValue)"
        }
    }

    /// The copy table. No string asks the user to pay, renew, update payment or
    /// subscribe on the web (OD-11; `BillingCopySteeringTests`).
    public static func make(_ kind: Kind, detail: String? = nil) -> PaywallNotice {
        switch kind {
        case .pendingApproval:
            return PaywallNotice(
                kind: kind, tone: .warning,
                title: String(localized: "Waiting for approval"),
                message: String(localized: "Your request was sent for approval. Pro unlocks once it's approved."),
                action: nil
            )
        case .purchaseNotConfirmed:
            return PaywallNotice(
                kind: kind, tone: .warning,
                title: String(localized: "Confirming your purchase"),
                message: String(localized: "The App Store completed your purchase, but ChapterFlow hasn't confirmed Pro for your account yet."),
                action: .checkAgain
            )
        case .restoreNothingFound:
            return PaywallNotice(
                kind: kind, tone: .warning,
                title: String(localized: "Nothing to restore"),
                message: String(localized: "No previous purchase was found for this Apple Account."),
                action: nil
            )
        case .restoreNotConfirmed:
            return PaywallNotice(
                kind: kind, tone: .warning,
                title: String(localized: "Purchase found"),
                message: String(localized: "We found a previous purchase, but ChapterFlow couldn't confirm it yet."),
                action: .retryRestore
            )
        case .restoreFailed:
            let base = String(localized: "The App Store couldn't restore your purchases.")
            return PaywallNotice(
                kind: kind, tone: .danger,
                title: String(localized: "Restore didn't finish"),
                message: detail.map { "\(base) \($0)" } ?? base,
                action: .retryRestore
            )
        case .needsHelp(let reason):
            return PaywallNotice(
                kind: kind, tone: .danger,
                title: String(localized: "Your purchase needs help"),
                message: String(localized: "\(reason.userFacingSummary) Contact support and we'll sort it out."),
                action: .contactSupport(ChapterFlowWebLinks.support)
            )
        }
    }
}

// MARK: - Subscription screen copy
//
// The Subscription screen's copy table lives beside the paywall's (`PaywallNotice`)
// so both surfaces' billing strings sit in one reviewed place.

/// Every state-dependent string the Subscription screen shows, visible text and
/// accessibility labels alike, in one table so `BillingCopySteeringTests` can
/// enumerate them per state (CR2-third-party-extensions-policy-02, OD-11).
///
/// No string asks the user to pay, renew, update payment, purchase or subscribe
/// on the web, or names a web price. A Stripe subscriber gets a neutral "manage
/// on the web" link to the OD-21 account-billing page, and nothing else links to
/// the web. "Free", "ChapterFlow Free" and "No active subscription" appear only
/// for ``SubscriptionDetailState/free``, which the server said (CL-049).
enum SubscriptionCopy {

    // MARK: Unknown plan and load errors (CL-049)

    static let unknownPlanTitle = String(localized: "Plan not confirmed")
    static let unknownPlanDetail = String(localized: "ChapterFlow hasn't confirmed your plan yet.")
    static let unknownPlanChip = String(localized: "Not confirmed")
    static let loadFailedMessage = String(localized: "We couldn't load your subscription details. Check your connection and try again.")
    static let retryLabel = String(localized: "Try Again")
    static let retryAccessibilityLabel = String(localized: "Try loading your plan again")

    // MARK: Web billing (Stripe only, CL-048)

    static let webBillingLabel = String(localized: "Manage on the Web")
    static let webBillingAccessibilityLabel = String(localized: "Manage on the web. Opens your ChapterFlow account in your browser.")

    // MARK: License (no web link)

    static let licenseTitle = String(localized: "License Management")
    static let licenseMessage = String(localized: "Your license is managed with your ChapterFlow account.")
    static let licenseAccessibilityLabel = String(localized: "License management. Your license is managed with your ChapterFlow account.")

    // MARK: App Store billing attention (Apple only)

    static let appStorePaymentLabel = String(localized: "Update Payment Method")
    static let appStorePaymentAccessibilityLabel = String(localized: "Update payment method in the App Store")

    // MARK: Header

    static func planLabel(_ state: SubscriptionDetailState) -> String {
        switch state {
        case .free: return String(localized: "ChapterFlow Free")
        case .unknown: return unknownPlanTitle
        default: return String(localized: "ChapterFlow Pro")
        }
    }

    static func sourceLabel(_ state: SubscriptionDetailState) -> String {
        switch state {
        case .appleActive, .applyCancelling, .appleGracePeriod, .appleBillingRetry, .applePending:
            return String(localized: "Apple subscription")
        case .appleExpired:        return String(localized: "Apple subscription (expired)")
        case .appleRevoked:        return String(localized: "Apple subscription (refunded)")
        case .stripeActive, .stripePastDue:
            return String(localized: "Web subscription")
        case .licenseActive:       return String(localized: "License")
        case .giftActive:          return String(localized: "Gift")
        case .adminOrOther(let rawSource, _):
            return sentenceCased(ProSourceKind(rawSource: rawSource).displayName)
        case .free:                return String(localized: "No active subscription")
        case .unknown:             return unknownPlanDetail
        }
    }

    static func statusChipLabel(_ state: SubscriptionDetailState) -> String {
        switch state {
        case .appleActive:         return String(localized: "Active")
        case .applyCancelling:     return String(localized: "Cancelling")
        case .appleGracePeriod:    return String(localized: "Grace Period")
        case .appleBillingRetry:   return String(localized: "Payment Issue")
        case .appleExpired:        return String(localized: "Expired")
        case .appleRevoked:        return String(localized: "Refunded")
        case .applePending:        return String(localized: "Pending")
        case .stripeActive(_, let cancels):
            return cancels ? String(localized: "Cancelling") : String(localized: "Active")
        case .stripePastDue:       return String(localized: "Billing Issue")
        case .licenseActive, .giftActive, .adminOrOther:
            return String(localized: "Active")
        case .free:                return String(localized: "Free")
        case .unknown:             return unknownPlanChip
        }
    }

    static func headerAccessibilityLabel(_ state: SubscriptionDetailState) -> String {
        String(localized: "\(planLabel(state)) — \(sourceLabel(state)) — Status: \(statusChipLabel(state))")
    }

    // MARK: Billing attention banner

    static func bannerTitle(_ state: SubscriptionDetailState) -> String {
        switch state {
        case .appleGracePeriod: return String(localized: "Payment Failed")
        case .appleBillingRetry: return String(localized: "Billing Unavailable")
        case .stripePastDue: return String(localized: "Billing Issue")
        default: return String(localized: "Attention Required")
        }
    }

    static func bannerMessage(_ state: SubscriptionDetailState) -> String {
        switch state {
        case .appleGracePeriod:
            return String(localized: "Your payment failed. Apple will retry billing before your grace period ends. Update your payment method to keep Pro access.")
        case .appleBillingRetry:
            return String(localized: "Your grace period has ended and billing is still failing. Update your payment method immediately to restore full Pro access.")
        case .stripePastDue:
            return String(localized: "Your web subscription has a billing issue. Pro access may end if it isn't resolved.")
        default:
            return String(localized: "Your subscription requires attention.")
        }
    }

    static func bannerAccessibilityLabel(_ state: SubscriptionDetailState) -> String {
        String(localized: "\(bannerTitle(state)). \(bannerMessage(state))")
    }

    /// Only Apple's billing states offer the App Store payment button.
    static func bannerOffersAppStorePayment(_ state: SubscriptionDetailState) -> Bool {
        switch state {
        case .appleGracePeriod, .appleBillingRetry: return true
        default: return false
        }
    }

    // MARK: Recovery

    static func recoveryMessage(_ state: SubscriptionDetailState) -> String? {
        switch state {
        case .appleExpired, .appleRevoked:
            return String(localized: "Your previous subscription has ended. Subscribe again to restore Pro access.")
        case .stripePastDue:
            return String(localized: "Your web subscription has a billing issue. You can review it in your ChapterFlow account.")
        default:
            return nil
        }
    }

    // MARK: Enumeration

    /// Every string the table can produce for `state`, for the steering test.
    static func strings(for state: SubscriptionDetailState) -> [String] {
        var strings = [
            planLabel(state), sourceLabel(state), statusChipLabel(state), headerAccessibilityLabel(state),
        ]
        if state.requiresBillingAttention {
            strings += [bannerTitle(state), bannerMessage(state), bannerAccessibilityLabel(state)]
            if bannerOffersAppStorePayment(state) {
                strings += [appStorePaymentLabel, appStorePaymentAccessibilityLabel]
            }
        }
        if let recovery = recoveryMessage(state) { strings.append(recovery) }
        if SubscriptionManagementLinks.webBillingURL(for: state) != nil {
            strings += [webBillingLabel, webBillingAccessibilityLabel]
        }
        if case .licenseActive = state {
            strings += [licenseTitle, licenseMessage, licenseAccessibilityLabel]
        }
        if case .unknown = state {
            strings += [unknownPlanDetail, retryLabel, retryAccessibilityLabel]
        }
        strings += [loadFailedMessage, retryLabel, retryAccessibilityLabel]
        return strings
    }

    private static func sentenceCased(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst()
    }
}

// MARK: - Links

/// The only web link on the Subscription screen (CL-048, invariant 17).
enum SubscriptionManagementLinks {
    /// The OD-21 account-billing page, offered only to a server-confirmed Stripe
    /// subscriber. Every other state, including license, gift, admin and an
    /// unknown source, gets no web link.
    static func webBillingURL(for state: SubscriptionDetailState) -> URL? {
        switch state {
        case .stripeActive, .stripePastDue:
            return ChapterFlowWebLinks.accountBilling
        default:
            return nil
        }
    }
}
