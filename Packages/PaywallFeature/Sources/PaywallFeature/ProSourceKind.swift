/// Classifies the raw backend `proSource` string for source-specific UI display.
///
/// The paywall uses this to show "already Pro" messaging for non-Apple sources
/// (Stripe, license, gift, etc.) and the App Store manage-subscription CTA only
/// for Apple subscriptions.
///
/// A missing (`nil`) or unrecognised source is ``unknown``, never Apple (CL-120,
/// W2-PAYWALL invariant 16): no App Store manage, refund or offer-code affordance
/// is offered for a Pro the server did not attribute to Apple, and the raw server
/// string is never displayed.
enum ProSourceKind: Equatable {
    case apple
    case stripe
    case license
    case gift
    case flowPoints
    case admin
    /// The server named no source, or one this client does not recognise.
    case unknown

    init(rawSource: String?) {
        switch rawSource {
        case "apple":         self = .apple
        case "stripe":        self = .stripe
        case "license":       self = .license
        case "gift_code":     self = .gift
        case "flow_points":   self = .flowPoints
        case "admin":         self = .admin
        default:              self = .unknown
        }
    }

    var isApple: Bool {
        if case .apple = self { return true }
        return false
    }

    /// Human-readable source label used in the "already Pro" banner and the
    /// Subscription screen. Neutral for ``unknown``.
    var displayName: String {
        switch self {
        case .apple:       return String(localized: "Apple subscription")
        case .stripe:      return String(localized: "web subscription")
        case .license:     return String(localized: "license")
        case .gift:        return String(localized: "gift")
        case .flowPoints:  return String(localized: "Flow Points")
        case .admin:       return String(localized: "admin grant")
        case .unknown:     return String(localized: "ChapterFlow account")
        }
    }
}
