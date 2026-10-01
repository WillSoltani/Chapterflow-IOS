import SwiftUI
import StoreKit

// MARK: - Product display wrapper

/// Display-friendly representation of a StoreKit product.
///
/// Separates the display data (usable in previews and tests) from the
/// live `Product` reference (needed only at purchase time).
public struct StoreProductInfo: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let displayPrice: String
    /// Period label such as "month" or "year".
    public let periodLabel: String
    /// Whether this is the popular/recommended pick.
    public let isPopular: Bool
    /// Introductory/trial offer display text — only populated when the user
    /// is confirmed eligible via `Product.SubscriptionInfo.isEligibleForIntroOffer`.
    public let introductoryOfferText: String?
    /// The raw decimal price value — used for savings-badge calculation. Nil in
    /// preview / test stubs where a live `Product` is unavailable.
    public let priceDecimalValue: Decimal?

    public init(
        id: String,
        displayName: String,
        displayPrice: String,
        periodLabel: String,
        isPopular: Bool,
        introductoryOfferText: String? = nil,
        priceDecimalValue: Decimal? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.displayPrice = displayPrice
        self.periodLabel = periodLabel
        self.isPopular = isPopular
        self.introductoryOfferText = introductoryOfferText
        self.priceDecimalValue = priceDecimalValue
    }

    /// Package-internal init from a live `Product`.
    ///
    /// `isEligibleForIntroOffer` gates the intro offer text: only users confirmed
    /// eligible via `Product.SubscriptionInfo.isEligibleForIntroOffer` see trial
    /// copy on the paywall. Ineligible users (who have previously redeemed the offer)
    /// see the regular pricing without a trial badge.
    init(product: Product, isPopular: Bool, isEligibleForIntroOffer: Bool = true) {
        self.id = product.id
        self.displayName = product.displayName
        self.displayPrice = product.displayPrice
        self.isPopular = isPopular

        if let period = product.subscription?.subscriptionPeriod {
            switch period.unit {
            case .day:   self.periodLabel = period.value == 1 ? "day" : "\(period.value) days"
            case .week:  self.periodLabel = period.value == 1 ? "week" : "\(period.value) weeks"
            case .month: self.periodLabel = period.value == 1 ? "month" : "\(period.value) months"
            case .year:  self.periodLabel = period.value == 1 ? "year" : "\(period.value) years"
            @unknown default: self.periodLabel = "period"
            }
        } else {
            self.periodLabel = "one-time"
        }

        self.priceDecimalValue = product.price

        if isEligibleForIntroOffer, let intro = product.subscription?.introductoryOffer {
            switch intro.paymentMode {
            case .freeTrial:
                self.introductoryOfferText = "Free \(intro.period.value)-\(intro.period.unit.singular) trial"
            case .payAsYouGo, .payUpFront:
                self.introductoryOfferText = "\(intro.displayPrice) intro offer"
            default:
                self.introductoryOfferText = nil
            }
        } else {
            self.introductoryOfferText = nil
        }
    }
}

private extension Product.SubscriptionPeriod.Unit {
    var singular: String {
        switch self {
        case .day:   return "day"
        case .week:  return "week"
        case .month: return "month"
        case .year:  return "year"
        @unknown default: return "period"
        }
    }
}

// MARK: - Win-back offer display

/// Display-friendly representation of a StoreKit win-back offer.
///
/// Contains only value types so it is Sendable and preview-safe.
/// The live `Product` and `Product.SubscriptionOffer` are retained internally
/// by `PaywallModel` and used exclusively at purchase time.
public struct WinBackDisplayInfo: Sendable, Equatable {
    public let productID: String
    public let productDisplayName: String
    /// StoreKit-localised price for the introductory offer period (e.g. "Free" or "$4.99").
    public let offerDisplayPrice: String
    /// Human-readable duration of the offer (e.g. "7 days", "3 months").
    public let offerPeriodText: String
    /// Regular subscription price after the offer period (StoreKit-localised).
    public let regularDisplayPrice: String
    /// Regular subscription period label (e.g. "year" or "month").
    public let regularPeriodLabel: String
    public let paymentMode: PaymentModeKind
    /// Identifier used to look up the offer at purchase time.
    public let offerID: String

    public enum PaymentModeKind: Sendable, Equatable {
        case freeTrial, payUpFront, payAsYouGo
    }

    /// Human-readable description of the full offer, suitable for a CTA.
    /// e.g. "7 days free, then $49.99/year"
    public var fullDescription: String {
        switch paymentMode {
        case .freeTrial:
            return "\(offerPeriodText) free, then \(regularDisplayPrice)/\(regularPeriodLabel)"
        case .payUpFront, .payAsYouGo:
            return "\(offerDisplayPrice) for \(offerPeriodText), then \(regularDisplayPrice)/\(regularPeriodLabel)"
        }
    }

    /// Public init for Xcode Previews (all-value-type parameters).
    public init(
        productID: String,
        productDisplayName: String,
        offerDisplayPrice: String,
        offerPeriodText: String,
        regularDisplayPrice: String,
        regularPeriodLabel: String,
        paymentMode: PaymentModeKind,
        offerID: String
    ) {
        self.productID = productID
        self.productDisplayName = productDisplayName
        self.offerDisplayPrice = offerDisplayPrice
        self.offerPeriodText = offerPeriodText
        self.regularDisplayPrice = regularDisplayPrice
        self.regularPeriodLabel = regularPeriodLabel
        self.paymentMode = paymentMode
        self.offerID = offerID
    }

    /// Package-internal init from live StoreKit objects.
    init(product: Product, offer: Product.SubscriptionOffer) {
        self.productID = product.id
        self.productDisplayName = product.displayName
        self.offerDisplayPrice = offer.displayPrice
        self.regularDisplayPrice = product.displayPrice
        self.offerID = offer.id ?? ""

        let offerPeriod = offer.period
        switch offerPeriod.unit {
        case .day:   offerPeriodText = offerPeriod.value == 1 ? "1 day" : "\(offerPeriod.value) days"
        case .week:  offerPeriodText = offerPeriod.value == 1 ? "1 week" : "\(offerPeriod.value) weeks"
        case .month: offerPeriodText = offerPeriod.value == 1 ? "1 month" : "\(offerPeriod.value) months"
        case .year:  offerPeriodText = offerPeriod.value == 1 ? "1 year" : "\(offerPeriod.value) years"
        @unknown default: offerPeriodText = "\(offerPeriod.value) periods"
        }

        if let sub = product.subscription?.subscriptionPeriod {
            switch sub.unit {
            case .day:   regularPeriodLabel = "day"
            case .week:  regularPeriodLabel = "week"
            case .month: regularPeriodLabel = "month"
            case .year:  regularPeriodLabel = "year"
            @unknown default: regularPeriodLabel = "period"
            }
        } else {
            regularPeriodLabel = "period"
        }

        switch offer.paymentMode {
        case .freeTrial:  paymentMode = .freeTrial
        case .payAsYouGo: paymentMode = .payAsYouGo
        default:          paymentMode = .payUpFront
        }
    }
}
