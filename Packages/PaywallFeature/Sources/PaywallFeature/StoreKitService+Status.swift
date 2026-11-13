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
        var statusReadFailed = false
        do {
            let products = try await Product.products(for: configured)
            try requireActive(generation: generation)
            let groupIDs = Set(products.compactMap { $0.subscription?.subscriptionGroupID })
            for groupID in groupIDs.sorted() {
                let statuses = try await Product.SubscriptionInfo.status(for: groupID)
                try requireActive(generation: generation)
                renewals.append(contentsOf: statuses.map(Self.renewalEntry(from:)))
            }
        } catch StoreKitServiceError.inactive {
            throw StoreKitServiceError.inactive
        } catch where error.isCancellation {
            throw CancellationError()
        } catch {
            statusReadFailed = true
            log.warning("StoreKit subscription-group status could not be read")
        }

        return StoreKitStatusResolver.resolve(
            currentEntitlements: entitlements,
            renewalStatuses: renewals,
            configuredProductIDs: configured,
            statusReadFailed: statusReadFailed
        )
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
