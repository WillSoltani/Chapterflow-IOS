import CoreKit
import Foundation
import StoreKit

// MARK: - Local subscription status (CL-050)

extension StoreKitService {

    /// Computes the local subscription status from `Transaction.currentEntitlements`
    /// AND the subscription-group status (`Product.SubscriptionInfo.status(for:)`)
    /// of every configured product's group, through ``StoreKitStatusResolver``.
    ///
    /// `currentEntitlements` omits an expired or revoked subscription, so the group
    /// status is what makes lapsed (win-back) and billing-retry states reachable.
    /// This status never grants access; the backend gates.
    public func currentSubscriptionStatus() async throws -> SubscriptionStatus {
        let generation = try activeGeneration()
        let configured = config.allProductIDs

        var entitlements: [StoreKitStatusResolver.CurrentEntitlementEntry] = []
        for await result in Transaction.currentEntitlements {
            try requireActive(generation: generation)
            let transaction = result.unsafePayloadValue
            guard configured.contains(transaction.productID) else { continue }
            var isVerified = false
            if case .verified = result { isVerified = true }
            entitlements.append(StoreKitStatusResolver.CurrentEntitlementEntry(
                productID: transaction.productID,
                isVerified: isVerified,
                expirationDate: transaction.expirationDate,
                revocationDate: transaction.revocationDate
            ))
        }

        var renewals: [StoreKitStatusResolver.RenewalEntry] = []
        let statusReadFailed = try await readSubscriptionGroupStatuses {
            let products = try await Product.products(for: configured)
            try requireActive(generation: generation)
            let groupIDs = Set(products.compactMap { $0.subscription?.subscriptionGroupID })
            for groupID in groupIDs.sorted() {
                let statuses = try await Product.SubscriptionInfo.status(for: groupID)
                try requireActive(generation: generation)
                renewals.append(contentsOf: statuses.map(Self.renewalEntry(from:)))
            }
        }

        return StoreKitStatusResolver.resolve(
            currentEntitlements: entitlements,
            renewalStatuses: renewals,
            configuredProductIDs: configured,
            statusReadFailed: statusReadFailed
        )
    }

    /// Runs the subscription-group status read and says whether it failed.
    ///
    /// A failed read is not fatal: the status resolves from
    /// `currentEntitlements` alone, marked as read without the group status. A
    /// service made inactive rethrows as such, and a cancelled read, in any
    /// shape (`CancellationError`, `URLError(.cancelled)` or the `NSError` it
    /// bridges from), rethrows as `CancellationError`: it is never a failed
    /// read (V4-02). The status read has no injectable seam of its own
    /// (`Product.products(for:)`), so this is where its classification is
    /// tested.
    func readSubscriptionGroupStatuses(_ read: () async throws -> Void) async throws -> Bool {
        do {
            try await read()
            return false
        } catch StoreKitServiceError.inactive {
            throw StoreKitServiceError.inactive
        } catch where error.isCancellation {
            throw CancellationError()
        } catch {
            log.warning("StoreKit subscription-group status could not be read")
            return true
        }
    }

    static func renewalEntry(from status: Product.SubscriptionInfo.Status) -> StoreKitStatusResolver.RenewalEntry {
        let transaction = status.transaction.unsafePayloadValue
        var isVerified = false
        if case .verified = status.transaction, case .verified = status.renewalInfo {
            isVerified = true
        }
        return StoreKitStatusResolver.RenewalEntry(
            productID: transaction.productID,
            state: renewalState(status.state),
            isVerified: isVerified,
            expirationDate: transaction.expirationDate
        )
    }

    static func renewalState(_ state: Product.SubscriptionInfo.RenewalState) -> StoreKitStatusResolver.RenewalState {
        switch state {
        case .subscribed: return .subscribed
        case .inGracePeriod: return .inGracePeriod
        case .inBillingRetryPeriod: return .inBillingRetryPeriod
        case .expired: return .expired
        case .revoked: return .revoked
        default: return .unrecognized
        }
    }
}
