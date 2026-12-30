import Foundation
import StoreKit
import CoreKit
import Models
import Networking

/// What one read of `GET /book/me/entitlements` said about this account.
enum ServerPlanRead: Sendable, Equatable {
    /// `plan == PRO` and `proStatus == "active"`.
    case confirmedPro
    /// `plan == PRO` with another status, such as `past_due`. The account has Pro
    /// access, but this does not confirm a purchase that was just made.
    case proNeedsAttention
    /// The server answered and did not confirm Pro.
    case notPro
    /// The read failed; nothing is known (unknown ≠ FREE).
    case unavailable
}

// MARK: - Purchase, restore and confirmation (W2-PAYWALL stage 2)

extension PaywallModel {

    // MARK: Purchase

    /// Initiates a standard purchase for the product with `productID`.
    public func purchase(productID: String) async {
        guard let product = liveProducts[productID] else {
            errorMessage = "Product unavailable. Please try again."
            return
        }
        let storeKitService = storeKitService
        await runPurchase(productID: productID) {
            try await storeKitService.purchase(product)
        }
    }

    /// Purchases the available win-back offer.
    ///
    /// No-ops gracefully if no win-back offer is cached (e.g. user became ineligible
    /// between loading and tapping).
    public func purchaseWinBack() async {
        guard let info = winBackDisplay, !info.offerID.isEmpty else {
            errorMessage = "Win-back offer is no longer available. Please try again."
            return
        }
        let storeKitService = storeKitService
        await runPurchase(productID: info.productID) {
            try await storeKitService.purchaseWithWinBack(productID: info.productID, offerID: info.offerID)
        }
    }

    /// The shared post-purchase path of the standard and win-back CTAs.
    ///
    /// `.success` is shown only when the server confirmed Pro for this account:
    /// the verify reply's entitlement (``AppleVerifyReply/confirmsPro``) or the
    /// follow-up `GET /book/me/entitlements`. A verify `2xx` that confirms no Pro,
    /// or a failed follow-up read, is `.awaitingConfirmation`: the App Store took
    /// the money and the server accepted the transaction, so it is never "failed"
    /// (invariant 3). A permanent rejection is the needs-help state, not an error.
    func runPurchase(
        productID: String,
        _ attempt: () async throws -> PurchaseResult
    ) async {
        purchaseState = .purchasing
        errorMessage = nil
        restoreOutcome = nil
        do {
            switch try await attempt() {
            case .purchased(let reply):
                analytics.track(.purchase(productId: productID))
                awaitingProductID = productID
                let read = await readServerPlan()
                if reply.confirmsPro {
                    serverConfirmedPro()
                }
                if reply.confirmsPro || read == .confirmedPro {
                    awaitingProductID = nil
                    purchaseState = .success(productID: productID)
                } else {
                    purchaseState = .awaitingConfirmation
                }
            case .pending:
                awaitingProductID = productID
                purchaseState = .pendingApproval
            case .userCancelled:
                purchaseState = .idle
            }
        } catch StoreKitServiceError.rejected(let reason) {
            needsHelp = PurchaseNeedsHelp(reason: reason)
            purchaseState = .idle
        } catch {
            purchaseState = .failed(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    /// The "Check Again" action of the not-yet-confirmed purchase notice: re-reads
    /// the server entitlement. A confirmed Pro moves the paywall to `.success`.
    public func checkPurchaseConfirmation() async {
        await readServerPlan()
    }

    // MARK: Restore

    /// Restores prior purchases and ends in exactly one visible outcome
    /// (``restoreOutcome``), or in nothing at all when the user cancelled the
    /// App Store sign-in (invariant 5).
    public func restorePurchases() async {
        purchaseState = .restoring
        errorMessage = nil
        restoreOutcome = nil

        let result: RestoreResult
        do {
            result = try await storeKitService.restorePurchases()
        } catch {
            let message = error.localizedDescription
            purchaseState = .failed(message)
            errorMessage = message
            restoreOutcome = .failed(message)
            return
        }
        if result == .userCancelled {
            purchaseState = .idle
            return
        }

        let read = await readServerPlan()
        var replyConfirmsPro = false
        if case .restored(let replies) = result {
            replyConfirmsPro = replies.contains(where: \.confirmsPro)
        }
        if replyConfirmsPro {
            serverConfirmedPro()
        }
        if replyConfirmsPro || read == .confirmedPro {
            restoreOutcome = .restored
            purchaseState = .success(productID: "")
            return
        }

        switch result {
        case .restored, .foundButNotConfirmed:
            restoreOutcome = .foundButNotConfirmed
        case .nothingToRestore:
            restoreOutcome = .nothingToRestore
        case .needsHelp(let reason):
            restoreOutcome = .needsHelp(reason)
            needsHelp = PurchaseNeedsHelp(reason: reason)
        case .userCancelled:
            break
        }
        purchaseState = .idle
    }

    // MARK: Entitlement refresh

    /// Fetches the latest subscription status from StoreKit and the backend entitlement.
    ///
    /// The backend entitlement is authoritative for gating — this keeps the local
    /// `subscriptionStatus` in sync with the server view, which may differ when
    /// the user subscribes via a different platform (web/Stripe).
    ///
    /// Also updates `proSource` so the paywall can show source-specific "already Pro"
    /// messaging.
    ///
    /// **Never double-charges:** if the backend confirms Pro (any source),
    /// `subscriptionStatus.isPro` is `true` and the paywall guard prevents
    /// presenting the purchase flow.
    public func refreshEntitlement() async {
        await readServerPlan()
    }

    /// One server read, applied to the paywall state. Returns what the server said.
    ///
    /// - Server confirms Pro: StoreKit's state is preferred so billing banners
    ///   (grace period, billing retry) surface; the needs-help state clears; a
    ///   purchase waiting for approval or confirmation becomes `.success`.
    /// - Server says Pro with another status: access is the same, but nothing that
    ///   waits for a purchase to be confirmed changes.
    /// - Server says not Pro: a StoreKit lapsed (`.expired`/`.revoked`) or
    ///   `.inBillingRetry` status is kept so the win-back offer and the billing
    ///   banner can show (CL-050). None of them is `isPro`, so nothing is granted.
    /// - Read failed: the last known status is kept (no flicker, no guess).
    @discardableResult
    func readServerPlan() async -> ServerPlanRead {
        let storeStatus = (try? await storeKitService.currentSubscriptionStatus()) ?? .unknown
        let entitlement: Entitlement
        do {
            let response: EntitlementResponse = try await apiClient.send(Endpoints.getEntitlements())
            entitlement = response.entitlement
        } catch {
            return .unavailable
        }

        let evaluator = EntitlementEvaluator()
        if evaluator.isPro(entitlement) {
            subscriptionStatus = storeStatus.isPro ? storeStatus : .subscribed(productID: "", expirationDate: nil)
            proSource = entitlement.proSource
            guard evaluator.isProInGoodStanding(entitlement) else {
                syncNeedsHelpFromMemory()
                return .proNeedsAttention
            }
            serverConfirmedPro()
            return .confirmedPro
        }
        subscriptionStatus = Self.statusWhenServerIsNotPro(storeStatus)
        proSource = nil
        syncNeedsHelpFromMemory()
        return .notPro
    }

    /// The paywall status when the server did not confirm Pro: StoreKit's lapsed
    /// and billing-retry states survive (they never grant access); everything
    /// else, including a local StoreKit "active" the server has not accepted, is
    /// `.notSubscribed`.
    nonisolated static func statusWhenServerIsNotPro(_ storeStatus: SubscriptionStatus) -> SubscriptionStatus {
        switch storeStatus {
        case .expired, .revoked, .inBillingRetry:
            return storeStatus
        case .unknown, .notSubscribed, .subscribed, .pending, .inGracePeriod:
            return .notSubscribed
        }
    }

    /// The server confirmed Pro: the needs-help state clears and the account's
    /// remembered rejections are marked resolved (invariant 13), never forgotten,
    /// so the automatic paths still never post them again (invariant 12). A
    /// purchase that was waiting for approval or for confirmation is now confirmed.
    func serverConfirmedPro() {
        needsHelp = nil
        rejectionMemory?.resolveAll()
        switch purchaseState {
        case .pendingApproval, .awaitingConfirmation:
            purchaseState = .success(productID: awaitingProductID ?? "")
            awaitingProductID = nil
        case .idle, .purchasing, .restoring, .success, .failed:
            break
        }
    }

    /// Seeds ``needsHelp`` from the account's rejection memory (the most recent
    /// record a server-confirmed Pro has not resolved). Never clears it: only a
    /// server-confirmed Pro does.
    func syncNeedsHelpFromMemory() {
        if let latest = rejectionMemory?.unresolvedRejections.last {
            needsHelp = PurchaseNeedsHelp(reason: latest.reason)
        }
    }

    // MARK: Notices

    /// The banners the paywall shows, in display order: the purchase state, the
    /// last restore outcome, then the needs-help state.
    public var notices: [PaywallNotice] {
        var notices: [PaywallNotice] = []
        switch purchaseState {
        case .pendingApproval:
            notices.append(.make(.pendingApproval))
        case .awaitingConfirmation:
            notices.append(.make(.purchaseNotConfirmed))
        case .idle, .purchasing, .restoring, .success, .failed:
            break
        }
        switch restoreOutcome {
        case .nothingToRestore:
            notices.append(.make(.restoreNothingFound))
        case .foundButNotConfirmed:
            notices.append(.make(.restoreNotConfirmed))
        case .failed(let message):
            notices.append(.make(.restoreFailed, detail: message))
        case .needsHelp(let reason) where needsHelp == nil:
            notices.append(.make(.needsHelp(reason)))
        case .restored, .needsHelp, .none:
            break
        }
        if let needsHelp {
            notices.append(.make(.needsHelp(needsHelp.reason)))
        }
        return notices
    }
}
