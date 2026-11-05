import UIKit
import SwiftUI

/// Root view controller for the Action Extension, which saves the selected
/// question to the reader's ChapterFlow captures.
///
/// Reads the selected text from the action's `NSExtensionItem` payload and embeds
/// `ActionView` (SwiftUI) via `UIHostingController`.
/// Never imports or opens the main SwiftData store (RF4).
///
/// The order matters: `ActionView` stages the question and only then calls
/// back here to finish the request. This controller writes nothing, so there
/// is no path on which the sheet closes for a question the outbox did not keep.
/// It does not try to launch the app: Apple documents that for the Today and
/// iMessage extension points only, so from here it would quietly do nothing.
///
/// What the selection means, and what the screen shows while it arrives, is
/// decided by ``ExtensionPayloadResolver`` (SharedExtensionKit), the same
/// decision the Share extension uses: a selection the host has not handed over
/// by the deadline is shown as "couldn't read what was shared" with a retry,
/// never as "no text selected", and one that arrives late still replaces it.
/// The loading loop is ``ExtensionPayloadLoader`` (SharedExtensionKit, executed
/// by `ExtensionPayloadLoaderTests`): it re-reads the host for every attempt,
/// loads from that attempt's attachments and reports every reading with the
/// attempt that asked for it (V3-10).
final class ActionViewController: UIViewController {

    private var hostingController: UIHostingController<ActionView>?

    /// The capture-time session (D2-EXTENSION-ATTRIBUTION).
    private lazy var session: CaptureSession = resolveCaptureSession()

    /// Loads the selection and says what the screen shows. Selected text only
    /// (the activation rule is NSExtensionActivationSupportsText), so there is
    /// no URL slot to fall back from.
    private lazy var loader = ExtensionPayloadLoader(
        accepting: [.text],
        readHost: { [weak self] in self?.readHostSelection() },
        changed: { [weak self] in self?.present() }
    )

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        present()
        loader.load()
    }

    // MARK: - Text extraction

    /// The host's items as they are now; the loader calls this once per
    /// attempt, so Try Again asks the host again.
    private func readHostSelection() -> ExtensionPayloadShare? {
        guard let item = extensionContext?.inputItems.first as? NSExtensionItem else { return nil }
        return ExtensionPayloadShare(
            attachments: (item.attachments ?? []).map { $0 as any ExtensionPayloadAttachment },
            sourceTitle: item.attributedTitle?.string ?? item.attributedContentText?.string
        )
    }

    private func present() {
        let actionView = ActionView(
            payload: loader.state,
            session: session,
            onRetry: { [weak self] in self?.loader.retry() },
            onStaged: { [weak self] in self?.finishAfterConfirmedSave() },
            onCancel: { [weak self] in self?.dismissExtension() }
        )

        if let existing = hostingController {
            existing.rootView = actionView
        } else {
            let hc = UIHostingController(rootView: actionView)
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

    /// Closes the extension once the question is staged.
    ///
    /// `ActionView` calls this only after the outbox confirmed the row by
    /// reading it back. The copy of record is that row: the app imports it into
    /// the reader's captures the next time it opens, which is all the screen
    /// told the reader.
    private func finishAfterConfirmedSave() {
        dismissExtension()
    }

    private func dismissExtension() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
