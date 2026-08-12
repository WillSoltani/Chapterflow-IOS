import Foundation

/// Decides, exactly once, what a notification service extension delivers.
///
/// The service extension has two callers that race by construction: the media
/// fetch finishing, and `serviceExtensionTimeWillExpire()` firing. Both must
/// funnel through this gate so that:
///
/// - the notification is delivered **exactly once** — never twice, and
/// - the notification is **never dropped**; every path yields a delivery
///   decision, and
/// - a refused, failed or unfinished fetch delivers the **plain** notification
///   with no attachment, so the content never claims an image the user cannot
///   see.
///
/// It is a pure value type so the extension can hold it under its own lock and
/// so this logic is testable on the host toolchain, where
/// `UNNotificationServiceExtension` does not exist.
public struct RichMediaDeliveryGate: Sendable, Equatable {

    public enum Decision: Sendable, Equatable {
        /// Deliver the enriched content with the fetched attachment.
        case deliverWithMedia
        /// Deliver the content with **no** attachment. The reason is `nil` when
        /// the payload named no media at all.
        case deliverPlain(RichMediaRefusal?)
        /// Something already delivered this notification; do nothing.
        case alreadyDelivered

        /// True when this decision hands content to the system.
        public var delivers: Bool { self != .alreadyDelivered }

        /// True when this decision attaches media. A decision that does not
        /// attach media must not produce content claiming an image.
        public var attachesMedia: Bool { self == .deliverWithMedia }
    }

    public private(set) var hasDelivered = false

    public init() {}

    /// Resolves the outcome of the media fetch into a delivery decision.
    ///
    /// - Parameters:
    ///   - mediaAvailable: whether an attachment was actually produced.
    ///   - refusal: the bound or failure that stopped the fetch, if any.
    public mutating func resolve(mediaAvailable: Bool, refusal: RichMediaRefusal?) -> Decision {
        guard !hasDelivered else { return .alreadyDelivered }
        hasDelivered = true
        return mediaAvailable ? .deliverWithMedia : .deliverPlain(refusal)
    }

    /// Resolves the service extension's time budget expiring: deliver the plain
    /// notification now, because a killed extension delivers nothing.
    public mutating func resolveTimeExpiry() -> Decision {
        resolve(mediaAvailable: false, refusal: .cancelled)
    }
}
