import Foundation
import CoreKit

/// Why the server will never accept a StoreKit transaction (or why the app never
/// posts it). The category a "purchase needs help" state shows; the raw server
/// code is kept separately for diagnostics.
public enum PermanentRejectionReason: String, Codable, Sendable, Equatable, CaseIterable {
    /// The transaction is family-shared. The app never posts it (OD-05: Family
    /// Sharing disabled; the backend answers `400 family_shared_not_supported`).
    case familySharingUnsupported = "family_sharing_unsupported"
    /// The purchase is bound to a different ChapterFlow account.
    case linkedToAnotherAccount = "linked_to_another_account"
    /// The purchase's account binding is missing, malformed or unusable.
    case accountLinkUnavailable = "account_link_unavailable"
    /// The product, app, environment, group, type or ownership is not one the
    /// server accepts.
    case purchaseNotSupported = "purchase_not_supported"
    /// The signed transaction itself was rejected as invalid.
    case invalidTransaction = "invalid_transaction"

    /// One neutral sentence naming the category. No web-purchase steering (OD-11).
    public var userFacingSummary: String {
        switch self {
        case .familySharingUnsupported:
            return String(localized: "Family Sharing isn't supported for ChapterFlow Pro.")
        case .linkedToAnotherAccount:
            return String(localized: "This App Store purchase is linked to a different ChapterFlow account.")
        case .accountLinkUnavailable:
            return String(localized: "This App Store purchase couldn't be linked to your account.")
        case .purchaseNotSupported:
            return String(localized: "This App Store purchase isn't supported by ChapterFlow.")
        case .invalidTransaction:
            return String(localized: "This App Store purchase couldn't be validated.")
        }
    }
}

/// How a verify failure affects the transaction it was about.
public enum VerifyFailureClass: Sendable, Equatable {
    /// The server will never accept this transaction. Remember it; stop automatic re-posts.
    case permanent(PermanentRejectionReason)
    /// The failure says nothing final about the transaction. It stays retryable.
    case transient
    /// Account state (signed out, re-auth, forbidden) or local lifecycle, not a
    /// verdict on the transaction. Never remembered.
    case neither
}

/// Classifies `POST /book/me/billing/apple/verify` failures (CL-051, invariant 11).
///
/// Built over `AppError` exactly as `Networking/ErrorEnvelope.swift` maps the
/// deployed envelope today: `400 invalid_*` arrives as `.invalidInput` (the code
/// is lost), `403` as `.forbidden`, `503 verifier_unavailable` as
/// `.verifierUnavailable`, and every other status as `.server(code:)`.
/// Codes from `~/cf-wt/backend-ref` @ `ef6f6a7ee`
/// `app/app/api/book/_lib/apple-verify-service-core.ts`: policy `:79-132`,
/// account binding `:134-163`, JWS `:165-199`, `unsupported_transaction`
/// `:275-287`/`:339-345`, `transaction_already_claimed` `:293-298`/`:318-323`,
/// `entitlement_confirmation_unavailable` `:370-375`.
public enum VerifyFailureClassifier {

    /// Every 400/409 policy, binding or claim code the deployed route emits.
    /// Any code not listed here (including both 503 codes,
    /// `apple_verification_unavailable` and `entitlement_confirmation_unavailable`)
    /// is transient.
    public static let permanentServerCodes: [String: PermanentRejectionReason] = [
        // Purchase policy (applePurchasePolicyError, :79-132)
        "bundle_mismatch": .purchaseNotSupported,
        "app_apple_id_mismatch": .purchaseNotSupported,
        "transaction_environment_mismatch": .purchaseNotSupported,
        "product_not_allowed": .purchaseNotSupported,
        "subscription_group_mismatch": .purchaseNotSupported,
        "unsupported_transaction_type": .purchaseNotSupported,
        "unsupported_ownership_type": .purchaseNotSupported,
        "family_shared_not_supported": .familySharingUnsupported,
        // Account binding (appleAccountBindingError, :134-163)
        "account_identifier_unsupported": .accountLinkUnavailable,
        "account_token_required": .accountLinkUnavailable,
        "account_token_malformed": .accountLinkUnavailable,
        "account_token_mismatch": .linkedToAnotherAccount,
        // Transaction shape and claim (:275-287, :293-298, :318-323, :339-345)
        "unsupported_transaction": .purchaseNotSupported,
        "transaction_already_claimed": .linkedToAnotherAccount,
    ]

    /// Classifies an `AppError`. A case added to `AppError` later lands in
    /// `default:` and is transient (never remembered).
    public static func classify(_ error: AppError) -> VerifyFailureClass {
        switch error {
        case .server(let code, _, _, _):
            return permanentServerCodes[code].map(VerifyFailureClass.permanent) ?? .transient
        case .invalidInput:
            // How `400 invalid_transaction` (and any `400 invalid_*`) arrives.
            return .permanent(.invalidTransaction)
        case .unauthenticated, .reauthRequired, .forbidden:
            return .neither
        default:
            // .offline, .rateLimited, .verifierUnavailable, .notFound, .decoding,
            // and any case added later.
            return .transient
        }
    }

    /// Classifies any error a verify flight can throw. Cancellation and the
    /// service's own lifecycle errors are `.neither`; any other non-`AppError`
    /// failure is transient.
    public static func classify(_ error: any Error) -> VerifyFailureClass {
        if let appError = error as? AppError { return classify(appError) }
        if error is CancellationError { return .neither }
        if let serviceError = error as? StoreKitServiceError {
            switch serviceError {
            case .inactive, .accountBindingUnavailable: return .neither
            case .rejected(let reason): return .permanent(reason)
            case .unverified, .noProductsFound: return .transient
            }
        }
        return .transient
    }
}
