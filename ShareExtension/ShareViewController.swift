import UIKit
import SwiftUI

/// Root view controller for the Share Extension.
///
/// Embeds `ShareView` (SwiftUI) inside a `UIHostingController`.  Receives the
/// shared `NSExtensionItem` payloads (text, URL, web page) and passes them to the
/// SwiftUI layer.  Never imports or opens the main SwiftData store (RF4).
///
/// Two things are decided here rather than in the view. The session is resolved
/// once, at launch, so every capture in this launch is stamped with the account
/// that was active when the reader invoked the extension. And the host's
/// payload is loaded under a deadline, so a provider that never calls back
/// cannot leave the reader on a spinner.
///
/// What the payload means, and what the screen shows while it arrives, is not
/// decided here: ``ExtensionPayloadResolver`` (SharedExtensionKit) picks the
/// attachment, coerces the item, turns an expired deadline into a retryable
/// "couldn't read what was shared" state rather than an empty share, and lets a
/// payload that arrives late replace only that state. Nor is the loading loop:
/// ``ExtensionPayloadLoader`` (SharedExtensionKit, executed by
/// `ExtensionPayloadLoaderTests`) re-reads the host for every attempt, loads
/// each question from that attempt's attachments and reports every reply with
/// the attempt that asked for it (V3-10). This controller hands it the host's
/// items and redraws when it says the screen changed.
final class ShareViewController: UIViewController {

    private var hostingController: UIHostingController<ShareView>?

    /// The capture-time session (D2-EXTENSION-ATTRIBUTION).
    private lazy var session: CaptureSession = resolveCaptureSession()

    /// Loads the share and says what the screen shows. A link over text,
    /// wherever it sits among the attachments; the text slot is the fallback
    /// when the link slot reads blank or unreadable.
    private lazy var loader = ExtensionPayloadLoader(
        accepting: [.url, .text],
        readHost: { [weak self] in self?.readHostShare() },
        changed: { [weak self] in self?.present() }
    )

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // Draw the loading state before asking for anything, so the reader
        // never faces a blank sheet.
        present()
        loader.load()
    }

    // MARK: - Shared content extraction

    /// The host's items as they are now; the loader calls this once per
    /// attempt, so Try Again asks the host again rather than replaying the
    /// question that failed.
    private func readHostShare() -> ExtensionPayloadShare? {
        guard let item = extensionContext?.inputItems.first as? NSExtensionItem else { return nil }
        return ExtensionPayloadShare(
            attachments: (item.attachments ?? []).map { $0 as any ExtensionPayloadAttachment },
            sourceTitle: item.attributedContentText?.string ?? item.attributedTitle?.string
        )
    }

    private func present() {
        let shareView = ShareView(
            payload: loader.state,
            session: session,
            onRetry: { [weak self] in self?.loader.retry() },
            onFinish: { [weak self] in self?.finish() },
            onCancel: { [weak self] in self?.finish() }
        )

        if let existing = hostingController {
            existing.rootView = shareView
        } else {
            let hc = UIHostingController(rootView: shareView)
            addChild(hc)
            hc.view.frame = view.bounds
            hc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            hc.view.backgroundColor = .clear
            view.addSubview(hc.view)
            hc.didMove(toParent: self)
            hostingController = hc
        }
    }

    // MARK: - Actions

    /// Dismisses the sheet. Nothing is claimed here: whether the capture was
    /// kept was decided by ``commitToOutbox(_:)`` and already shown.
    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
