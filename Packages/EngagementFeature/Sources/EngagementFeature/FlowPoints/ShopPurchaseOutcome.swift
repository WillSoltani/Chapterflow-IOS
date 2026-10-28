import CoreKit
import Foundation

// MARK: - ShopPurchaseOutcome

/// What a cosmetic purchase (`POST /book/me/shop`) came to, in the reader's terms.
///
/// The route's refusals are all HTTP 400 (`me/shop/route.ts:163,168-174,182`;
/// `_lib/flow-points-repo.ts:1547-1548`). ``classify(_:)`` is the ONE place
/// those codes are matched, against the `AppError` the production client maps
/// them to (`ErrorEnvelope.swift`: a 400 `invalid_*` becomes `.invalidInput`,
/// any other 400 `.server(code:)`). Its tests feed real status + body through
/// the live client, so a change in that mapping fails a test instead of
/// silently turning "already owned" into a generic failure.
public enum ShopPurchaseOutcome: Equatable, Sendable {
    /// The server confirmed the purchase; `balance` is its balance afterwards.
    /// (The route's own `message` says to equip the item "from your profile
    /// settings", a web control iOS does not have, so it is not shown.)
    case purchased(itemId: String, balance: Int)
    /// The server answered 2xx, but its body could not be read: the purchase
    /// went through (the points are spent), its details are unavailable, and
    /// the screen refetches the balance.
    case purchasedDetailsUnavailable
    /// 400 `already_owned`.
    case alreadyOwned
    /// 400 `tier_required`, with the server's wording when it sent one.
    case tierRequired(message: String?)
    /// 400 `insufficient_points`.
    case insufficientPoints
    /// 400 `invalid_item`: the item is not in the server's catalog.
    case invalidItem
    /// No answer arrived (offline or the connection dropped): the purchase is
    /// NOT confirmed either way, so the screen refetches the balance.
    case notConfirmed
    /// Any other refusal, with words safe to show.
    case failed(message: String)

    /// The outcome a purchase error stands for. Every `AppError` case a
    /// sibling package adds lands in `default:` as a plain failure.
    public static func classify(_ error: AppError) -> ShopPurchaseOutcome {
        switch error {
        case .server(let code, let message, _, _):
            switch code {
            case "already_owned":       return .alreadyOwned
            case "tier_required":       return .tierRequired(message: message.isEmpty ? nil : message)
            case "insufficient_points": return .insufficientPoints
            case "invalid_item":        return .invalidItem
            default:                    return .failed(message: failureText(error))
            }
        case .invalidInput:
            // The shop route's only `invalid_*` refusal for a body this app
            // sends (`{itemId}` from the catalog it just read) is `invalid_item`.
            return .invalidItem
        case .offline:
            // No answer: the request may or may not have reached the server.
            return .notConfirmed
        case .decoding:
            // The client throws `.decoding` only for a 2xx body it could not
            // read (`APIClient.swift` decode step): the server accepted it.
            return .purchasedDetailsUnavailable
        default:
            return .failed(message: failureText(error))
        }
    }

    /// The sentence the shop shows for this outcome. The alert appears as soon
    /// as the outcome is set, BEFORE the balance refetch runs (and offline that
    /// refetch cannot reach the server), so no sentence may claim the balance
    /// was refreshed.
    public var message: String {
        switch self {
        case .purchased(_, let balance):
            return String(localized: "Purchased. Your balance is now \(balance) Insight Points.")
        case .purchasedDetailsUnavailable:
            return String(localized: "The shop accepted your purchase, but its reply couldn't be read. Check your balance before buying anything else.")
        case .alreadyOwned:
            return String(localized: "You already own this item.")
        case .tierRequired(let message):
            return message ?? String(localized: "Reach the required tier to buy this item.")
        case .insufficientPoints:
            return String(localized: "You don't have enough Insight Points for this item yet.")
        case .invalidItem:
            return String(localized: "This item isn't available anymore.")
        case .notConfirmed:
            return String(localized: "We couldn't confirm the purchase. Check your balance once you're back online before trying again.")
        case .failed(let message):
            return message
        }
    }

    /// `true` only when the server answered 2xx to the purchase.
    public var isPurchased: Bool {
        switch self {
        case .purchased, .purchasedDetailsUnavailable: return true
        default: return false
        }
    }

    /// The alert title: one honest heading per outcome. An unknown outcome is
    /// "not confirmed", never "not purchased" (the request may have arrived).
    public var title: LocalizedStringResource {
        switch self {
        case .purchased, .purchasedDetailsUnavailable: return "Purchased"
        case .notConfirmed: return "Purchase Not Confirmed"
        case .alreadyOwned, .tierRequired, .insufficientPoints, .invalidItem, .failed: return "Not Purchased"
        }
    }

    private static func failureText(_ error: AppError) -> String {
        error.errorDescription ?? String(localized: "Something went wrong. Please try again.")
    }
}
