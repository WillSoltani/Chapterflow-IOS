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
    /// StoreKit reported no entitling transaction for this Apple ID.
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
            case .checkAgain: return "Check Again"
            case .retryRestore: return "Try Again"
            case .contactSupport: return "Contact Support"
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
                title: "Waiting for approval",
                message: "Your request was sent for approval. Pro unlocks once it's approved.",
                action: nil
            )
        case .purchaseNotConfirmed:
            return PaywallNotice(
                kind: kind, tone: .warning,
                title: "Confirming your purchase",
                message: "The App Store completed your purchase, but ChapterFlow hasn't confirmed Pro for your account yet.",
                action: .checkAgain
            )
        case .restoreNothingFound:
            return PaywallNotice(
                kind: kind, tone: .warning,
                title: "Nothing to restore",
                message: "No previous purchase was found for this Apple ID.",
                action: nil
            )
        case .restoreNotConfirmed:
            return PaywallNotice(
                kind: kind, tone: .warning,
                title: "Purchase found",
                message: "We found a previous purchase, but ChapterFlow couldn't confirm it yet.",
                action: .retryRestore
            )
        case .restoreFailed:
            let suffix = detail.map { " \($0)" } ?? ""
            return PaywallNotice(
                kind: kind, tone: .danger,
                title: "Restore didn't finish",
                message: "The App Store couldn't restore your purchases.\(suffix)",
                action: .retryRestore
            )
        case .needsHelp(let reason):
            return PaywallNotice(
                kind: kind, tone: .danger,
                title: "Your purchase needs help",
                message: "\(reason.userFacingSummary) Contact support and we'll sort it out.",
                action: .contactSupport(ChapterFlowWebLinks.support)
            )
        }
    }
}
