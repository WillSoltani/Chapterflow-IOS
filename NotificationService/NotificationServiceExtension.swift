import Foundation
import os
import UserNotifications
import RichNotificationCore

/// Notification Service Extension entry point.
///
/// Intercepts pushes whose APNs payload contains `"mutable-content": 1` and:
/// - Fetches and attaches any media referenced in the payload, inside the bounds
///   declared by `RichMediaBudget` (size, wall clock, decoded memory, host).
/// - Delivers the enriched content, or the **plain** notification on refusal,
///   failure or time expiry — the alert is never dropped, and never claims an
///   image the user cannot see.
///
/// Delivery happens exactly once. `serviceExtensionTimeWillExpire()` and the
/// fetch task race by construction, so both go through `deliver(attachment:refusal:)`,
/// which resolves `RichMediaDeliveryGate` under `lock`.
///
/// RF4: reads only from the push payload. Never opens the SwiftData store and
/// never writes to the App Group container.
final class NotificationServiceExtension: UNNotificationServiceExtension, @unchecked Sendable {

    // concurrency-invariant: every access to contentHandler / bestAttemptContent /
    // gate is performed while holding `lock`, because the fetch task completes on
    // a cooperative-pool thread. `fetchTask` itself is touched only from
    // didReceive/serviceExtensionTimeWillExpire, which the system calls on one
    // queue.
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?
    private var gate = RichMediaDeliveryGate()
    private var fetchTask: Task<Void, Never>?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let mutable = request.content.mutableCopy() as? UNMutableNotificationContent else {
            // Nothing to enrich — deliver the push exactly as it arrived.
            contentHandler(request.content)
            return
        }
        // A push may only claim an attachment this extension actually produced.
        mutable.attachments = []

        lock.lock()
        self.contentHandler = contentHandler
        self.bestAttemptContent = mutable
        lock.unlock()

        let payload = PushPayloadParser.parse(mutable.userInfo)

        fetchTask = Task { [weak self, payload] in
            let result = await AttachmentBuilder.build(from: payload)
            guard let self else { return }
            switch result {
            case .attached(let attachment):
                self.deliver(attachment: attachment, refusal: nil)
            case .skipped(let refusal):
                self.deliver(attachment: nil, refusal: refusal)
            }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        // Time budget exhausted. Cancel the fetch — nothing keeps downloading —
        // and deliver the plain notification. Never drop the alert.
        fetchTask?.cancel()
        deliver(attachment: nil, refusal: .cancelled)
    }

    // MARK: - Delivery

    /// Delivers the notification exactly once, via `RichMediaDeliveryGate`.
    ///
    /// Without an attachment the content is delivered with `attachments` empty:
    /// a refused or unfinished fetch degrades to a correct plain notification
    /// rather than one that claims media the user cannot see.
    private func deliver(attachment: UNNotificationAttachment?, refusal: RichMediaRefusal?) {
        lock.lock()
        let decision = gate.resolve(mediaAvailable: attachment != nil, refusal: refusal)
        guard decision.delivers, let handler = contentHandler else {
            lock.unlock()
            return
        }
        let content = bestAttemptContent
        content?.attachments = decision.attachesMedia ? [attachment].compactMap { $0 } : []
        contentHandler = nil
        bestAttemptContent = nil
        lock.unlock()

        Self.log(decision)
        if let content {
            handler(content)
        }
    }

    /// Records why media was or was not attached.
    ///
    /// The refusal raw value names the rule that fired and nothing else — no URL,
    /// host, payload, token, account or user content ever reaches the log.
    private static func log(_ decision: RichMediaDeliveryGate.Decision) {
        switch decision {
        case .deliverWithMedia:
            logger.debug("rich media attached")
        case .deliverPlain(let refusal):
            logger.debug("rich media not attached: \(refusal?.rawValue ?? "no-media-in-payload", privacy: .public)")
        case .alreadyDelivered:
            break
        }
    }

    private static let logger = Logger(subsystem: "com.chapterflow.ios", category: "notification-service")
}
