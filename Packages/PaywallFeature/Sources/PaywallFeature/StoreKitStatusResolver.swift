import Foundation

/// Pure, value-typed mapping from StoreKit subscription state to the local
/// ``SubscriptionStatus`` (CL-050, invariant 10).
///
/// StoreKit's `Transaction.currentEntitlements` omits an expired or revoked
/// subscription, so a lapsed or billing-retry subscriber is only visible through
/// `Product.SubscriptionInfo.status(for:)` for the subscription group. The service
/// reads both and hands their values here; this type never touches StoreKit, so
/// every rule is unit-testable.
///
/// Only VERIFIED entries for CONFIGURED products count. An unverified,
/// unconfigured or unrecognised entry never produces a billing banner or a
/// win-back offer. The result never grants access: gating is the backend's.
public enum StoreKitStatusResolver {

    /// The renewal state of one subscription-group status, as a value.
    public enum RenewalState: Sendable, Equatable {
        case subscribed
        case inGracePeriod
        case inBillingRetryPeriod
        case expired
        case revoked
        /// A state this client does not recognise.
        case unrecognized
    }

    /// One `Product.SubscriptionInfo.Status` of the configured group.
    public struct RenewalEntry: Sendable, Equatable {
        public let productID: String
        public let state: RenewalState
        /// `true` only when both the renewal info and the transaction verified.
        public let isVerified: Bool
        public let expirationDate: Date?

        public init(productID: String, state: RenewalState, isVerified: Bool, expirationDate: Date? = nil) {
            self.productID = productID
            self.state = state
            self.isVerified = isVerified
            self.expirationDate = expirationDate
        }
    }

    /// One `Transaction.currentEntitlements` element.
    public struct CurrentEntitlementEntry: Sendable, Equatable {
        public let productID: String
        public let isVerified: Bool
        public let expirationDate: Date?
        public let revocationDate: Date?

        public init(productID: String, isVerified: Bool, expirationDate: Date? = nil, revocationDate: Date? = nil) {
            self.productID = productID
            self.isVerified = isVerified
            self.expirationDate = expirationDate
            self.revocationDate = revocationDate
        }
    }

    /// Resolves the local subscription status.
    ///
    /// Precedence (best standing first): subscribed, grace period, a verified
    /// current entitlement with no group status, billing retry, revoked, expired.
    /// - Parameters:
    ///   - statusReadFailed: the group status could not be read (StoreKit threw).
    ///     With no verified current entitlement that is `.unknown`, never
    ///     `.notSubscribed` (unknown is not empty).
    public static func resolve(
        currentEntitlements: [CurrentEntitlementEntry],
        renewalStatuses: [RenewalEntry],
        configuredProductIDs: Set<String>,
        statusReadFailed: Bool = false,
        now: Date = Date()
    ) -> SubscriptionStatus {
        let configuredEntitlements = currentEntitlements.filter { configuredProductIDs.contains($0.productID) }
        let entitlements = configuredEntitlements.filter(\.isVerified)
        let configuredStatuses = renewalStatuses.filter { configuredProductIDs.contains($0.productID) }
        let statuses = configuredStatuses.filter(\.isVerified)

        func expiration(for productID: String, fallback: Date?) -> Date? {
            entitlements.first { $0.productID == productID }?.expirationDate ?? fallback
        }

        if let entry = statuses.first(where: { $0.state == .subscribed }) {
            return .subscribed(
                productID: entry.productID,
                expirationDate: expiration(for: entry.productID, fallback: entry.expirationDate)
            )
        }
        if let entry = statuses.first(where: { $0.state == .inGracePeriod }) {
            return .inGracePeriod(
                productID: entry.productID,
                expirationDate: expiration(for: entry.productID, fallback: entry.expirationDate)
            )
        }
        if entitlements.contains(where: { isRevoked($0, now: now) }) {
            return .revoked
        }
        if let entitlement = entitlements.first {
            return .subscribed(productID: entitlement.productID, expirationDate: entitlement.expirationDate)
        }
        if let entry = statuses.first(where: { $0.state == .inBillingRetryPeriod }) {
            return .inBillingRetry(productID: entry.productID)
        }
        if statuses.contains(where: { $0.state == .revoked }) {
            return .revoked
        }
        if let entry = statuses.first(where: { $0.state == .expired }) {
            return .expired(productID: entry.productID)
        }
        // Something about a configured product exists that we cannot interpret
        // (unverified or unrecognised), or the group status could not be read:
        // say unknown, never "not subscribed".
        if statusReadFailed || !configuredStatuses.isEmpty || !configuredEntitlements.isEmpty {
            return .unknown
        }
        return .notSubscribed
    }

    private static func isRevoked(_ entry: CurrentEntitlementEntry, now: Date) -> Bool {
        guard let revoked = entry.revocationDate else { return false }
        return revoked <= now
    }
}
