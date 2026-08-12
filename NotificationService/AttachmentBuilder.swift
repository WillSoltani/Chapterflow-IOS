import Foundation
import UserNotifications
import RichNotificationCore

/// Turns the media URL in a push payload into a `UNNotificationAttachment`,
/// within the bounds declared by `RichMediaBudget`.
///
/// This type lives in the extension target (not `RichNotificationCore`) because
/// `UNNotificationAttachment` is iOS-only. Every bound — byte size, wall clock,
/// decoded-memory ceiling, allowed host, allowed media type — lives in
/// `BoundedRichMediaLoader` and is unit-tested on the host toolchain.
///
/// RF4: uses only the push payload — no SwiftData store access, and nothing is
/// written into the App Group container.
enum AttachmentBuilder {

    /// What the builder was able to do. `.skipped(nil)` means the payload named
    /// no media at all; `.skipped(reason)` means a bound refused it. In both
    /// cases the caller delivers the plain notification — never a notification
    /// claiming an image the user cannot see, and never no notification.
    enum Result {
        case attached(UNNotificationAttachment)
        case skipped(RichMediaRefusal?)

        var attachment: UNNotificationAttachment? {
            if case .attached(let attachment) = self { return attachment }
            return nil
        }
    }

    /// Fetches and attaches the payload's media. Never throws: the caller relies
    /// on always having something to deliver.
    static func build(
        from payload: PushPayload,
        budget: RichMediaBudget = .standard,
        source: (any RichMediaByteSource)? = nil
    ) async -> Result {
        guard let preparation = AttachmentPreparation.prepare(from: payload) else {
            return .skipped(nil)
        }

        let loader = BoundedRichMediaLoader(
            budget: budget,
            source: source ?? RichMediaTransport(budget: budget)
        )

        // Exactly one fetch per notification.
        let outcome = await loader.load(preparation)
        guard let asset = outcome.asset else {
            return .skipped(outcome.refusal)
        }

        guard let attachment = makeAttachment(from: asset) else {
            return .skipped(.localWriteFailed)
        }
        return .attached(attachment)
    }

    // MARK: - Local file handoff

    /// Writes `asset` to a private temporary directory and wraps it in a
    /// `UNNotificationAttachment`.
    ///
    /// The file lives in the extension's own `NSTemporaryDirectory()` — never the
    /// App Group container — and exists only until the system takes ownership of
    /// it. Every failure path removes the directory, so a refused or failed
    /// attachment leaves nothing behind.
    private static func makeAttachment(from asset: RichMediaAsset) -> UNNotificationAttachment? {
        let fileManager = FileManager.default
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cf-notification-media-\(UUID().uuidString)", isDirectory: true)

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let fileURL = directory.appendingPathComponent(asset.suggestedFilename)
        do {
            try asset.data.write(to: fileURL, options: .atomic)
            let attachment = try UNNotificationAttachment(
                identifier: "cf-image-\(UUID().uuidString)",
                url: fileURL,
                // The type hint is the format measured from the bytes themselves,
                // not the URL's path extension.
                options: [UNNotificationAttachmentOptionsTypeHintKey: asset.uniformTypeIdentifier]
            )
            // The system moves the file into its own attachment store; the
            // directory is then empty and safe to remove. If it is not empty the
            // system kept a reference, so it is left alone.
            if (try? fileManager.contentsOfDirectory(atPath: directory.path))?.isEmpty == true {
                try? fileManager.removeItem(at: directory)
            }
            return attachment
        } catch {
            try? fileManager.removeItem(at: directory)
            return nil
        }
    }
}
