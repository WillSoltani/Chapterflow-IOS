import UIKit
import SwiftUI
import UniformTypeIdentifiers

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
final class ActionViewController: UIViewController {

    private var hostingController: UIHostingController<ActionView>?

    /// The capture-time session (D2-EXTENSION-ATTRIBUTION).
    private lazy var session: CaptureSession = resolveCaptureSession()

    /// How long the host gets before its selection is treated as absent.
    private static let payloadDeadline: TimeInterval = 5

    private var hasResolvedPayload = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        present(capture: nil)
        loadSelectedText()
    }

    // MARK: - Text extraction

    private func loadSelectedText() {
        // A bound that fails to the empty state rather than hanging.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.payloadDeadline) { [weak self] in
            self?.resolve(AskCapture(text: nil, sourceTitle: nil))
        }

        guard let item = extensionContext?.inputItems.first as? NSExtensionItem else {
            resolve(AskCapture(text: nil, sourceTitle: nil))
            return
        }

        let providers = item.attachments ?? []
        let sourceTitle = item.attributedTitle?.string
            ?? item.attributedContentText?.string

        let textType = UTType.plainText.identifier

        if let textProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(textType) }) {
            textProvider.loadItem(forTypeIdentifier: textType) { [weak self] itemValue, _ in
                let text = itemValue as? String
                DispatchQueue.main.async {
                    self?.resolve(AskCapture(text: text, sourceTitle: sourceTitle))
                }
            }
        } else {
            resolve(AskCapture(text: nil, sourceTitle: sourceTitle))
        }
    }

    /// First payload wins, so a late provider cannot replace what the reader is
    /// already looking at.
    private func resolve(_ capture: AskCapture) {
        guard !hasResolvedPayload else { return }
        hasResolvedPayload = true
        present(capture: capture)
    }

    private func present(capture: AskCapture?) {
        let actionView = ActionView(
            capture: capture,
            session: session,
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
