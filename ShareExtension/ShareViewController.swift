import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// Root view controller for the Share Extension.
///
/// Embeds `ShareView` (SwiftUI) inside a `UIHostingController`.  Receives the
/// shared `NSExtensionItem` payloads (text, URL, web page) and passes them to the
/// SwiftUI layer.  Never imports or opens the main SwiftData store (RF4).
///
/// Two things are decided here rather than in the view. The session is resolved
/// once, at launch, so every capture in this launch is stamped with the account
/// that was active when the reader invoked the extension. And the host's
/// payload is loaded under a deadline: a provider that never calls back leaves
/// the reader on a spinner forever, so an unanswered load resolves to the empty
/// state instead.
final class ShareViewController: UIViewController {

    private var hostingController: UIHostingController<ShareView>?

    /// The capture-time session (D2-EXTENSION-ATTRIBUTION).
    private lazy var session: CaptureSession = resolveCaptureSession()

    /// How long a host provider gets before its payload is treated as absent.
    private static let payloadDeadline: TimeInterval = 5

    private var hasResolvedPayload = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // Draw the loading state before asking for anything, so the reader
        // never faces a blank sheet.
        present(capture: nil)
        loadSharedContent()
    }

    // MARK: - Shared content extraction

    private func loadSharedContent() {
        // A bound that fails to the empty state rather than hanging: whatever
        // the host does or does not do, this resolves.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.payloadDeadline) { [weak self] in
            self?.resolve(SharedCapture(text: nil, url: nil, sourceTitle: nil))
        }

        guard let item = extensionContext?.inputItems.first as? NSExtensionItem else {
            resolve(SharedCapture(text: nil, url: nil, sourceTitle: nil))
            return
        }

        let providers = item.attachments ?? []
        let title = item.attributedContentText?.string
            ?? item.attributedTitle?.string

        // Prefer URL over plain text when both are present.
        let urlType = UTType.url.identifier
        let textType = UTType.plainText.identifier
        let webpageType = "public.url"

        if let urlProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(urlType) || $0.hasItemConformingToTypeIdentifier(webpageType) }) {
            let typeId = urlProvider.hasItemConformingToTypeIdentifier(urlType) ? urlType : webpageType
            urlProvider.loadItem(forTypeIdentifier: typeId) { [weak self] item, _ in
                let urlString: String?
                if let url = item as? URL {
                    urlString = url.absoluteString
                } else if let str = item as? String {
                    urlString = str
                } else {
                    urlString = nil
                }
                DispatchQueue.main.async {
                    self?.resolve(SharedCapture(text: nil, url: urlString, sourceTitle: title))
                }
            }
        } else if let textProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(textType) }) {
            textProvider.loadItem(forTypeIdentifier: textType) { [weak self] item, _ in
                let text = item as? String
                DispatchQueue.main.async {
                    self?.resolve(SharedCapture(text: text, url: nil, sourceTitle: title))
                }
            }
        } else {
            resolve(SharedCapture(text: nil, url: nil, sourceTitle: title))
        }
    }

    /// Accepts the first payload to arrive and ignores the rest, so a provider
    /// that answers after the deadline cannot replace what the reader is
    /// already editing.
    private func resolve(_ capture: SharedCapture) {
        guard !hasResolvedPayload else { return }
        hasResolvedPayload = true
        present(capture: capture)
    }

    private func present(capture: SharedCapture?) {
        let shareView = ShareView(
            capture: capture,
            session: session,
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
