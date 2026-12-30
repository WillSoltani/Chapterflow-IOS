import Foundation
import StoreKit
import CoreKit
import Models
import Networking
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Subscription Detail State

/// Comprehensive subscription lifecycle state for the management screen.
///
/// Derived from both the backend `Entitlement` and the local StoreKit status.
/// For Apple subscriptions, StoreKit is authoritative for billing lifecycle
/// (grace period, billing retry, etc.). For non-Apple sources, the backend
/// entitlement is the only signal.
public enum SubscriptionDetailState: Sendable, Equatable {
    // MARK: Apple states
    /// Active Apple subscription that will auto-renew.
    case appleActive(productID: String, renewsAt: Date?)
    /// Active Apple subscription set to cancel at period end.
    case applyCancelling(productID: String, expiresAt: Date?)
    /// In grace period: payment failed but Pro access continues temporarily.
    case appleGracePeriod(productID: String, expiresAt: Date?)
    /// Grace period ended; Apple is retrying billing.
    case appleBillingRetry(productID: String)
    /// Apple subscription has expired and was not renewed.
    case appleExpired(productID: String)
    /// Apple subscription was refunded or revoked.
    case appleRevoked
    /// Purchase pending parental approval (Ask-to-Buy) or SCA.
    case applePending

    // MARK: Non-Apple states
    /// Active Stripe (web) subscription.
    case stripeActive(renewsAt: Date?, cancelsAtPeriodEnd: Bool)
    /// Stripe subscription is past-due; payment failed.
    case stripePastDue(renewsAt: Date?)
    /// Active license-key grant.
    case licenseActive(key: String?, expiresAt: Date?)
    /// Active gift-code grant.
    case giftActive(expiresAt: Date?)
    /// Admin grant, Flow Points, or a Pro whose source the server did not name
    /// or this client does not recognise. `sourceName` is the server's raw
    /// `proSource` (empty when it named none). It is classified through
    /// ``ProSourceKind`` for display and never shown raw (CL-120).
    case adminOrOther(sourceName: String, expiresAt: Date?)

    // MARK: Free
    /// The server said FREE (directly, or through an honored cached answer).
    case free

    // MARK: Unknown
    /// The server has not confirmed a plan: before the first answer, or after a
    /// failed load with no honored cached answer (CL-049, invariant 6), or the
    /// server named a plan this client does not recognise (V2-02). Never
    /// rendered as Free; the screen offers Retry and shows the load error.
    case unknown

    // MARK: - Derived helpers

    /// `true` when the state confers Pro access (including grace period).
    public var isPro: Bool {
        switch self {
        case .appleActive, .applyCancelling, .appleGracePeriod, .appleBillingRetry,
             .applePending, .stripeActive, .stripePastDue,
             .licenseActive, .giftActive, .adminOrOther:
            return true
        case .appleExpired, .appleRevoked, .free, .unknown:
            return false
        }
    }

    /// `true` when the Subscription screen has something to list under Details.
    ///
    /// A past-due Stripe plan has not: the server's date is the end of a billing
    /// period, which says neither when billing stopped nor when access ends.
    var hasDetails: Bool {
        switch self {
        case .stripePastDue, .free, .unknown: return false
        default: return true
        }
    }

    /// `true` when a billing-attention banner should be prominently shown.
    public var requiresBillingAttention: Bool {
        switch self {
        case .appleGracePeriod, .appleBillingRetry, .stripePastDue: return true
        default: return false
        }
    }

    /// The source for display in the plan header.
    var proSourceKind: ProSourceKind {
        switch self {
        case .appleActive, .applyCancelling, .appleGracePeriod,
             .appleBillingRetry, .appleExpired, .appleRevoked, .applePending:
            return .apple
        case .stripeActive, .stripePastDue:
            return .stripe
        case .licenseActive:
            return .license
        case .giftActive:
            return .gift
        case .adminOrOther(let rawSource, _):
            // `admin`, `flow_points`, or a source this client does not know.
            return ProSourceKind(rawSource: rawSource)
        case .free:
            return .apple // no source; Free can only subscribe through the App Store here
        case .unknown:
            return .unknown
        }
    }
}

// MARK: - Refund Request Outcome

public enum RefundRequestOutcome: Sendable, Equatable {
    case idle
    case success
    case userCancelled
    case failed(String)
}

// MARK: - SubscriptionManagementModel

/// Observable model driving `SubscriptionManagementView`.
///
/// Merges backend entitlement data with the local StoreKit subscription lifecycle
/// to produce a single `SubscriptionDetailState` the view can render without
/// conditional-nesting complexity.
///
/// Handles:
/// - Fetching fresh entitlement + StoreKit status on appear.
/// - Surfacing the correct CTA per source (Apple → `manageSubscriptionsSheet`;
///   Stripe → the web account-billing page; license/gift/other → neutral
///   informational text).
/// - An explicit unknown state with Retry and the load error when the server has
///   not confirmed a plan, and the needs-help state for a rejected purchase.
/// - In-app refund requests via SwiftUI's `.refundRequestSheet(for:isPresented:)`.
/// - StoreKit price-increase consent messages via `Message.messages`.
@Observable
@MainActor
public final class SubscriptionManagementModel {

    // MARK: - Public state

    /// The plan the screen shows. Starts from the honored cached server answer
    /// handed in at construction, or ``SubscriptionDetailState/unknown`` when
    /// there is none; never `.free` before the server said FREE (CL-049).
    public private(set) var detailState: SubscriptionDetailState
    public private(set) var isLoading = false
    /// The last refresh's failure, rendered by the screen; `nil` after a success.
    public private(set) var errorMessage: String?

    /// What the plan-status row says, with Retry beside it: the last load error,
    /// or "not confirmed yet" while the plan is ``SubscriptionDetailState/unknown``.
    /// `nil` when the screen shows a server-confirmed plan and the last load worked.
    public var planStatusMessage: String? {
        if let errorMessage { return errorMessage }
        return detailState == .unknown ? SubscriptionCopy.unknownPlanDetail : nil
    }

    /// A purchase the server will never accept, from the account's rejection
    /// memory (CL-051 / CL-118, invariant 13). Clears when the server confirms Pro.
    public private(set) var needsHelp: PurchaseNeedsHelp?
    public private(set) var refundOutcome: RefundRequestOutcome = .idle

    /// Transaction ID for SwiftUI's `.refundRequestSheet(for:isPresented:)`.
    /// `nil` when no active Apple transaction exists.
    public private(set) var activeTransactionID: UInt64?

    /// Drives `.refundRequestSheet` presentation.
    public var showRefundSheet = false

    /// Drives `.manageSubscriptionsSheet` presentation.
    public var showManageSubscriptionsSheet = false

    // MARK: - Dependencies

    private let storeKitService: any StoreKitServicing
    private let apiClient: any APIClientProtocol
    private let rejectionMemory: PermanentRejectionStore?
    private let log = AppLog(category: .billing)

    /// Owns the StoreKit `Message` listener. The ``TaskSlot`` cancels it on
    /// teardown via its `isolated deinit`, so no `nonisolated(unsafe)` opt-out
    /// is needed.
    private let messageListenerSlot = TaskSlot()

    // MARK: - Init

    /// - Parameters:
    ///   - seed: The account's honored cached server entitlement
    ///     (`EntitlementService.honoredEntitlement`), so the first frame shows the
    ///     plan the server last confirmed instead of a placeholder. `nil` starts
    ///     in ``SubscriptionDetailState/unknown``.
    ///   - rejectionMemory: The account's permanent-rejection memory
    ///     (`EntitlementService.rejectionMemory`), for the needs-help state.
    public init(
        storeKitService: any StoreKitServicing,
        apiClient: any APIClientProtocol,
        seed: Entitlement? = nil,
        rejectionMemory: PermanentRejectionStore? = nil
    ) {
        self.storeKitService = storeKitService
        self.apiClient = apiClient
        self.rejectionMemory = rejectionMemory
        self.detailState = seed.map { Self.computeState(entitlement: $0, skStatus: .unknown) } ?? .unknown
        syncNeedsHelpFromMemory()
    }

    // MARK: - Preview / test injection

    func inject(detailState: SubscriptionDetailState, transactionID: UInt64? = nil) {
        self.detailState = detailState
        self.activeTransactionID = transactionID
    }

    /// Resets the refund outcome back to `.idle`.
    /// Called from the view after the refund result alert is dismissed.
    public func resetRefundOutcome() {
        refundOutcome = .idle
    }

    // MARK: - Lifecycle

    public func onAppear() async {
        await refresh()
        startPriceConsentListener()
    }

    // MARK: - Refresh

    public func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            async let entitlementFetch: EntitlementResponse = apiClient.send(Endpoints.getEntitlements())
            async let skStatusFetch: SubscriptionStatus = storeKitService.currentSubscriptionStatus()
            let (response, skStatus) = try await (entitlementFetch, skStatusFetch)
            detailState = Self.computeState(entitlement: response.entitlement, skStatus: skStatus)
            activeTransactionID = await storeKitService.currentTransactionID()
            if EntitlementEvaluator().isProInGoodStanding(response.entitlement) {
                // The server confirmed Pro: the needs-help state clears and the
                // records are marked resolved, never forgotten (invariants 12-13).
                needsHelp = nil
                rejectionMemory?.resolveAll()
            }
        } catch {
            // The state stays as it was: the last server answer, or `.unknown`.
            log.warning("SubscriptionManagementModel: refresh failed — \(error.localizedDescription)")
            errorMessage = SubscriptionCopy.loadFailedMessage
        }
        syncNeedsHelpFromMemory()
    }

    /// Seeds ``needsHelp`` from the account's rejection memory (the most recent
    /// record a server-confirmed Pro has not resolved). Never clears it: only a
    /// server-confirmed Pro does.
    private func syncNeedsHelpFromMemory() {
        if let latest = rejectionMemory?.unresolvedRejections.last {
            needsHelp = PurchaseNeedsHelp(reason: latest.reason)
        }
    }

    // MARK: - Actions

    /// Presents the system App Store manage-subscriptions sheet.
    public func manageAppleSubscription() {
        showManageSubscriptionsSheet = true
    }

    /// Presents the in-app refund-request sheet.
    ///
    /// No-ops when no active Apple transaction ID is available (non-Apple sources
    /// are managed externally and don't support in-app refunds).
    public func requestRefund() {
        guard activeTransactionID != nil else { return }
        showRefundSheet = true
    }

    /// Called by the view after the refund sheet dismisses.
    public func handleRefundResult(_ result: Result<StoreKit.Transaction.RefundRequestStatus, StoreKit.Transaction.RefundRequestError>) {
        switch result {
        case .success(let status):
            switch status {
            case .success:
                refundOutcome = .success
            case .userCancelled:
                refundOutcome = .userCancelled
            @unknown default:
                refundOutcome = .userCancelled
            }
        case .failure(let error):
            refundOutcome = .failed(error.localizedDescription)
        }
    }

    // MARK: - Price-Increase Consent Listener

    /// Listens for StoreKit price-increase-consent messages and presents the
    /// system UI. Runs for the lifetime of this model.
    private func startPriceConsentListener() {
        guard !messageListenerSlot.isRunning else { return }
        messageListenerSlot.start { [weak self] in
            #if canImport(UIKit)
            for await message in Message.messages {
                guard message.reason == .priceIncreaseConsent else { continue }
                guard let self else { return }
                do {
                    guard let scene = UIApplication.shared.connectedScenes
                        .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
                    else { continue }
                    try await message.display(in: scene)
                } catch {
                    self.log.warning(
                        "SubscriptionManagementModel: price-consent display failed — \(error.localizedDescription)"
                    )
                }
            }
            #endif
        }
    }

    // MARK: - State Computation

    /// Computes the single comprehensive `SubscriptionDetailState` from both
    /// backend entitlement and local StoreKit status.
    ///
    /// For Apple sources, StoreKit is authoritative for billing lifecycle granularity
    /// (grace period, billing retry). For all other sources, the backend entitlement
    /// is the sole signal.
    nonisolated static func computeState(
        entitlement: Entitlement,
        skStatus: SubscriptionStatus
    ) -> SubscriptionDetailState {
        switch entitlement.plan {
        case .free:
            return .free
        case .unknown:
            // V2-02 (OWNER_DECISIONS §H): a plan this client does not recognise is
            // not confirmed. Never Free, and never Pro.
            return .unknown
        case .pro:
            break
        }

        let source = ProSourceKind(rawSource: entitlement.proSource)
        let periodEnd = parseDate(entitlement.currentPeriodEnd)
        let cancelAtEnd = entitlement.cancelAtPeriodEnd ?? false
        let isPastDue = entitlement.proStatus == "past_due"

        switch source {
        case .apple:
            return computeAppleState(
                skStatus: skStatus,
                backendPeriodEnd: periodEnd,
                backendCancelAtEnd: cancelAtEnd,
                backendIsPastDue: isPastDue
            )
        case .stripe:
            if isPastDue {
                return .stripePastDue(renewsAt: periodEnd)
            }
            return .stripeActive(renewsAt: periodEnd, cancelsAtPeriodEnd: cancelAtEnd)
        case .license:
            let licenseExpiry = parseDate(entitlement.licenseExpiresAt)
            return .licenseActive(key: entitlement.licenseKey, expiresAt: licenseExpiry)
        case .gift:
            return .giftActive(expiresAt: periodEnd)
        case .admin, .flowPoints, .unknown:
            // A neutral, non-Apple state: never `appleActive(productID: "")` for a
            // Pro the server did not attribute to Apple (CL-120, invariant 16).
            return .adminOrOther(sourceName: entitlement.proSource ?? "", expiresAt: periodEnd)
        }
    }

    private nonisolated static func computeAppleState(
        skStatus: SubscriptionStatus,
        backendPeriodEnd: Date?,
        backendCancelAtEnd: Bool,
        backendIsPastDue: Bool
    ) -> SubscriptionDetailState {
        switch skStatus {
        case .inGracePeriod(let pid, _):
            // StoreKit's date is the failed renewal's, already past. The grace
            // end comes from the server once it has recorded the failure.
            return .appleGracePeriod(productID: pid, expiresAt: backendIsPastDue ? backendPeriodEnd : nil)
        case .inBillingRetry(let pid):
            return .appleBillingRetry(productID: pid)
        case .revoked:
            return .appleRevoked
        case .expired(let pid):
            return .appleExpired(productID: pid)
        case .pending:
            return .applePending
        case .subscribed(let pid, let exp):
            if backendCancelAtEnd {
                return .applyCancelling(productID: pid, expiresAt: exp ?? backendPeriodEnd)
            }
            return .appleActive(productID: pid, renewsAt: exp ?? backendPeriodEnd)
        case .notSubscribed, .unknown:
            // Backend confirms Apple Pro but SK hasn't synced yet — trust backend.
            // A past-due Apple Pro is always its billing grace period.
            if backendIsPastDue {
                return .appleGracePeriod(productID: "", expiresAt: backendPeriodEnd)
            }
            if backendCancelAtEnd {
                return .applyCancelling(productID: "", expiresAt: backendPeriodEnd)
            }
            return .appleActive(productID: "", renewsAt: backendPeriodEnd)
        }
    }

    nonisolated static func parseDate(_ string: String?) -> Date? {
        guard let str = string else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: str) { return d }
        return ISO8601DateFormatter().date(from: str)
    }
}
