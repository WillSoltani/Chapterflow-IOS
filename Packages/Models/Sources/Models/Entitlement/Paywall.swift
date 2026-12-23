/// Paywall configuration returned alongside the entitlement.
///
/// Drives the upgrade screen UI without requiring a separate network call.
///
/// Every field may be missing: a value the server did not send, or sent in a
/// shape this build cannot read, is `nil` or left out of its list, and the rest
/// stays usable. With no `benefits` the upgrade screen shows its built-in list.
public struct Paywall: Codable, Sendable {
    public let price: String?
    public let pricingTiers: [PricingTier]
    /// The lines to show, never blank.
    public let benefits: [String]

    private enum CodingKeys: String, CodingKey { case price, pricingTiers, benefits }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        price = container.decodeFirst(String.self, keys: [.price])
        pricingTiers = (try? container.decodeLossy(PricingTier.self, forKey: .pricingTiers)) ?? []
        benefits = ((try? container.decodeLossy(String.self, forKey: .benefits)) ?? [])
            .filter { !$0.allSatisfy(\.isWhitespace) }
    }
}

/// A single pricing option displayed on the upgrade screen.
public struct PricingTier: Codable, Sendable {
    public let id: String?
    public let name: String?
    public let price: String?
    public let period: String?
    public let isPopular: Bool?
}
