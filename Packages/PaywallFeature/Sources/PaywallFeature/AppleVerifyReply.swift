import Foundation
import Models

/// The deployed reply of `POST /book/me/billing/apple/verify` (CL-004).
///
/// Contract authority: `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/_lib/apple-verify-service-core.ts:68-77` (the
/// `AppleVerificationResponse` type) and `:384-395` (the builder). Every `2xx`
/// body carries `transactionState` and an `entitlement` with `plan`,
/// `proStatus` and `cancelAtPeriodEnd`; `proSource` and `currentPeriodEnd` are
/// omitted whenever undefined. The body never carries the entitlement counts
/// (`freeBookSlots`, `unlockedBookIds`, `unlockedBooksCount`,
/// `remainingFreeStarts`), the license fields or `paywall`, so it is decoded
/// here and NOT as `EntitlementResponse`, whose decoding stays strict (unknown is
/// never empty). The full entitlement still comes only from
/// `GET /book/me/entitlements`.
///
/// `entitlement` describes the whole account after the server processed the
/// transaction: an Apple expiry never revokes Stripe, gift or admin Pro
/// (`guard: "apple_only"`, `:356-358`).
public struct AppleVerifyReply: Decodable, Sendable, Equatable {

    /// The server's view of the posted transaction.
    public enum TransactionState: Sendable, Equatable, Decodable {
        case active
        case expired
        case revoked
        /// A state this client does not recognise. Never treated as active.
        case unknown(String)

        public init(rawValue: String) {
            switch rawValue {
            case "active": self = .active
            case "expired": self = .expired
            case "revoked": self = .revoked
            default: self = .unknown(rawValue)
            }
        }

        public init(from decoder: any Decoder) throws {
            self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
        }
    }

    /// The account entitlement the server confirmed in the same call.
    public struct EntitlementVerdict: Decodable, Sendable, Equatable {
        public let plan: Entitlement.Plan
        public let proStatus: String
        public let proSource: String?
        public let currentPeriodEnd: String?
        public let cancelAtPeriodEnd: Bool

        public init(
            plan: Entitlement.Plan,
            proStatus: String,
            proSource: String? = nil,
            currentPeriodEnd: String? = nil,
            cancelAtPeriodEnd: Bool
        ) {
            self.plan = plan
            self.proStatus = proStatus
            self.proSource = proSource
            self.currentPeriodEnd = currentPeriodEnd
            self.cancelAtPeriodEnd = cancelAtPeriodEnd
        }
    }

    public let transactionState: TransactionState
    public let entitlement: EntitlementVerdict

    public init(transactionState: TransactionState, entitlement: EntitlementVerdict) {
        self.transactionState = transactionState
        self.entitlement = entitlement
    }

    /// `true` only when the server confirmed an active Pro entitlement for this
    /// account in this reply (`plan == "PRO"` and `proStatus == "active"`).
    ///
    /// Stricter than the access rule on purpose: an accepted purchase is always
    /// written as active, so a past-due Pro here is the older subscription and
    /// says nothing about the transaction that was just posted.
    public var confirmsPro: Bool {
        entitlement.plan == .pro && entitlement.proStatus == "active"
    }
}

extension AppleVerifyReply {
    /// Adapter for the package-internal `verificationOperation` test seam, whose
    /// historical type returns a full `EntitlementResponse`. The seam does not
    /// report a transaction state, so it is `.unknown`, never `.active`; absent
    /// status fields stay visibly absent (empty `proStatus` never confirms Pro).
    /// Production never uses this: it decodes the deployed body.
    init(verificationSeamResponse response: EntitlementResponse) {
        let entitlement = response.entitlement
        self.init(
            transactionState: .unknown("unreported-by-test-seam"),
            entitlement: EntitlementVerdict(
                plan: entitlement.plan,
                proStatus: entitlement.proStatus ?? "",
                proSource: entitlement.proSource,
                currentPeriodEnd: entitlement.currentPeriodEnd,
                cancelAtPeriodEnd: entitlement.cancelAtPeriodEnd ?? false
            )
        )
    }
}
