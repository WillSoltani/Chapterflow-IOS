import Foundation
import StoreKit
import CoreKit

// MARK: - Result types

/// The outcome of a `StoreKitService.purchase(_:)` call.
public enum PurchaseResult: Sendable, Equatable {
    /// The backend answered the verify call with a `2xx` and the transaction was
    /// finished. The associated reply is the server's verdict on that transaction;
    /// it confirms Pro only when ``AppleVerifyReply/confirmsPro`` is `true`.
    case purchased(AppleVerifyReply)
    /// The purchase is deferred (Ask-to-Buy awaiting parental approval, or SCA).
    case pending
    /// The user cancelled the purchase sheet.
    case userCancelled
}

/// The outcome of an explicit Restore Purchases (`StoreKitService.restorePurchases()`).
///
/// Every case is distinct so the paywall can say what happened; a restore never
/// ends silently. `AppStore.sync()` failures other than a cancelled App Store
/// sign-in are thrown instead (the *failed* outcome).
public enum RestoreResult: Sendable, Equatable {
    /// At least one entitling transaction was accepted by the server. The replies
    /// are the server's verdicts; Pro is confirmed only by a reply whose
    /// ``AppleVerifyReply/confirmsPro`` is `true`, or by a later entitlement read.
    case restored([AppleVerifyReply])
    /// StoreKit reported no entitling transaction for the configured products
    /// for this Apple Account.
    case nothingToRestore
    /// An entitling transaction was found but the server did not confirm it on
    /// this attempt (a transient verify failure). Retrying may succeed.
    case foundButNotConfirmed
    /// Every entitling transaction found was permanently rejected (or is
    /// family-shared). Retrying will not help; the user needs support.
    case needsHelp(PermanentRejectionReason)
    /// The user cancelled the App Store sign-in that `AppStore.sync()` presents.
    case userCancelled
}

/// The per-transaction result of a verify pass over StoreKit transactions.
///
/// Carries no transaction identifier (AGENTS.md §12: transaction ids are never
/// surfaced); the product id is enough for callers and tests to attribute it.
public struct StoreKitTransactionOutcome: Sendable, Equatable {
    public enum Result: Sendable, Equatable {
        /// The server answered `2xx`; the transaction was finished.
        case accepted(AppleVerifyReply)
        /// The server (or the local family-sharing check) rejected it permanently
        /// on this attempt. It was recorded in the rejection memory, not finished.
        case rejected(PermanentRejectionReason)
        /// An automatic pass skipped it because it is in the rejection memory.
        /// Nothing was posted and nothing was finished.
        case skippedPreviouslyRejected(PermanentRejectionReason)
        /// A transient failure (offline, 5xx, unknown code, ...), or an expired
        /// transaction in its billing grace period, which is not posted. Still
        /// retryable.
        case transientFailure(code: String)
        /// Account state (signed out, re-auth, forbidden), not a verdict on the
        /// transaction. Still retryable once the account state is fixed.
        case accountStateFailure(code: String)
        /// StoreKit could not verify the transaction locally. Never posted.
        case unverified
    }

    public let productID: String
    public let result: Result

    public init(productID: String, result: Result) {
        self.productID = productID
        self.result = result
    }
}

/// Errors specific to `StoreKitService` that are not covered by `AppError`.
public enum StoreKitServiceError: Error, LocalizedError, Sendable {
    /// StoreKit returned an `.unverified` transaction — never grant access.
    case unverified(Error)
    /// No products were found for the configured product IDs.
    case noProductsFound
    /// The account-owned service has been quiesced or permanently stopped.
    case inactive
    /// The authenticated Cognito subject is unavailable or is not an exact UUID.
    case accountBindingUnavailable
    /// The server will never accept this transaction (or it is family-shared and
    /// was never posted). It was recorded in the account's rejection memory and
    /// was not finished.
    case rejected(PermanentRejectionReason)

    public var errorDescription: String? {
        switch self {
        case .unverified:
            return "The purchase could not be verified. Please contact support."
        case .noProductsFound:
            return "Subscription products are unavailable right now. Please try again later."
        case .inactive:
            return "Purchases are unavailable for this session."
        case .accountBindingUnavailable:
            return "Purchases are unavailable for this account. Please sign in again."
        case .rejected(let reason):
            return reason.userFacingSummary
        }
    }
}

// MARK: - Protocol

/// Abstraction over the concrete `StoreKitService` actor, allowing
/// `PaywallModel` and tests to swap in a mock.
public protocol StoreKitServicing: Sendable {
    /// Fires whenever the entitlement may have changed (purchase, renewal, refund, revocation).
    var entitlementChanges: AsyncStream<Void> { get }

    func loadProducts() async throws -> [Product]
    func purchase(_ product: Product) async throws -> PurchaseResult

    /// Syncs with the App Store and re-verifies every entitling transaction for
    /// the configured products, returning exactly one ``RestoreResult``.
    /// An explicit restore posts a transaction even when the rejection memory
    /// holds it (one retry per restore). Throws when `AppStore.sync()` fails for
    /// any reason other than a cancelled sign-in.
    func restorePurchases() async throws -> RestoreResult

    func currentSubscriptionStatus() async throws -> SubscriptionStatus

    /// Re-verifies all currently-entitling Apple transactions with the backend,
    /// without calling `AppStore.sync()`. Used by `EntitlementService` reconciliation
    /// to process transactions the backend may have missed (e.g. after a renewal).
    /// Unlike `restorePurchases()`, this is safe to call on every foreground refresh:
    /// it is an automatic path, so it never re-posts a transaction held in the
    /// account's rejection memory. Returns one outcome per transaction considered.
    func verifyCurrentEntitlements() async throws -> [StoreKitTransactionOutcome]

    /// Returns the UInt64 transaction ID of the currently-entitling Apple transaction,
    /// or `nil` when no verified subscription transaction exists.
    ///
    /// Used to populate the in-app refund-request sheet
    /// (`Transaction.beginRefundRequest(for:in:)` / SwiftUI `.refundRequestSheet`).
    func currentTransactionID() async -> UInt64?

    /// Returns the set of configured product IDs for which the current user is eligible
    /// to receive an introductory offer (free trial or discounted intro price).
    ///
    /// Only products in the returned set should display trial/intro pricing on the
    /// paywall. Users who have previously redeemed an introductory offer for ANY
    /// product in the subscription group are ineligible.
    func introOfferEligibleProductIDs() async -> Set<String>

    /// Returns display info for the best eligible win-back offer across all configured
    /// products, or `nil` when the user has no lapsed subscription or no win-back
    /// offers are configured in App Store Connect.
    ///
    /// The App Store sorts eligible offers with the best offer first.
    func winBackDisplayInfo() async -> WinBackDisplayInfo?

    /// Purchases a subscription using a win-back offer identified by `offerID`
    /// for the product identified by `productID`.
    ///
    /// The verify-then-finish path is identical to `purchase(_:)`.
    func purchaseWithWinBack(productID: String, offerID: String) async throws -> PurchaseResult

    /// Hands this service the account-scoped rejection memory. `EntitlementService`
    /// calls it once, at construction, with the store built over the account's
    /// `KeyValueStore`; until then the service remembers rejections in memory only.
    @MainActor func adoptRejectionMemory(_ memory: PermanentRejectionStore)

    /// Reversibly quiesces account-bound StoreKit work and awaits listener cancellation.
    func pause() async
    /// Restarts the transaction listener after a reversible pause.
    func resume() async
    /// Permanently stops this account-bound service and awaits listener cancellation.
    func stop() async
}

// MARK: - Default implementations

/// No-op defaults so existing preview / test stubs only need to override methods they care about.
public extension StoreKitServicing {
    func introOfferEligibleProductIDs() async -> Set<String> { [] }
    func winBackDisplayInfo() async -> WinBackDisplayInfo? { nil }
    func purchaseWithWinBack(productID: String, offerID: String) async throws -> PurchaseResult { .userCancelled }
    @MainActor func adoptRejectionMemory(_ memory: PermanentRejectionStore) {}
    func pause() async {}
    func resume() async {}
    func stop() async {}
}
