import Foundation
import StoreKit

// MARK: - Offer eligibility and win-back

// Extracted from StoreKitService.swift (file_length budget); behaviour unchanged
// except that the win-back purchase shares `completePurchase` with `purchase(_:)`.
extension StoreKitService {

    /// Returns product IDs for which the current user is eligible for an introductory offer.
    ///
    /// Checks `Product.SubscriptionInfo.isEligibleForIntroOffer` per product.
    public func introOfferEligibleProductIDs() async -> Set<String> {
        guard lifecycleState == .active else { return [] }
        let generation = lifecycleGeneration
        let ids = config.allProductIDs
        guard !ids.isEmpty else { return [] }
        let products = (try? await Product.products(for: ids)) ?? []
        guard lifecycleState == .active,
              lifecycleGeneration == generation else { return [] }
        var eligible = Set<String>()
        for product in products {
            guard let subscription = product.subscription else { continue }
            if await subscription.isEligibleForIntroOffer {
                guard lifecycleState == .active,
                      lifecycleGeneration == generation else { return [] }
                eligible.insert(product.id)
            }
        }
        return eligible
    }

    /// Returns display info for the best eligible win-back offer.
    ///
    /// Checks `Product.SubscriptionInfo.RenewalInfo.eligibleWinBackOfferIDs`
    /// (sorted best-first by the App Store) against the configured win-back offers.
    public func winBackDisplayInfo() async -> WinBackDisplayInfo? {
        guard lifecycleState == .active else { return nil }
        let generation = lifecycleGeneration
        let ids = config.allProductIDs
        guard !ids.isEmpty else { return nil }
        let products = (try? await Product.products(for: ids)) ?? []
        guard lifecycleState == .active,
              lifecycleGeneration == generation else { return nil }

        for product in products {
            guard let subscription = product.subscription else { continue }
            let availableOffers = subscription.winBackOffers
            guard !availableOffers.isEmpty else { continue }

            // Pull subscription statuses to find which win-back offer IDs this user is eligible for.
            let statuses = (try? await product.subscription?.status) ?? []
            guard lifecycleState == .active,
                  lifecycleGeneration == generation else { return nil }
            var eligibleOfferIDs: [String] = []
            for status in statuses {
                if case .verified(let renewalInfo) = status.renewalInfo {
                    eligibleOfferIDs.append(contentsOf: renewalInfo.eligibleWinBackOfferIDs)
                }
            }

            // Match the first (best) eligible offer to its full offer object.
            guard let bestID = eligibleOfferIDs.first,
                  let offer = availableOffers.first(where: { $0.id == bestID })
            else { continue }

            return WinBackDisplayInfo(product: product, offer: offer)
        }
        return nil
    }

    /// Purchases a subscription using a win-back offer.
    ///
    /// Looks up the product and offer by ID, then calls `product.purchase(options:)`
    /// with `.winBackOffer(_:)`. The verify-then-finish path is identical to
    /// `purchase(_:)`, including posting the JWS to the backend.
    public func purchaseWithWinBack(productID: String, offerID: String) async throws -> PurchaseResult {
        let generation = try activeGeneration()
        let optionIntents = try purchaseOptionIntents(winBackOfferID: offerID)
        let products = (try? await Product.products(for: [productID])) ?? []
        try requireActive(generation: generation)
        guard let product = products.first else { throw StoreKitServiceError.noProductsFound }

        let result = try await performPurchase(product, optionIntents: optionIntents)
        try requireActive(generation: generation)
        return try await completePurchase(result, label: "Win-back purchase")
    }
}
