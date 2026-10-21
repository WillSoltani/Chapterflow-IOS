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
/// payload that arrives late replace only that state. This controller reports
/// each event to it and redraws when it says the screen changed.
final class ShareViewController: UIViewController {

    private var hostingController: UIHostingController<ShareView>?

    /// The capture-time session (D2-EXTENSION-ATTRIBUTION).
    private lazy var session: CaptureSession = resolveCaptureSession()

    /// What the screen shows, decided by the kit.
    private var resolver = ExtensionPayloadResolver()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // Draw the loading state before asking for anything, so the reader
        // never faces a blank sheet.
        present()
        loadSharedContent()
    }

    // MARK: - Shared content extraction

    /// Asks the host for its payload, once per attempt.
    ///
    /// The deadline is armed for THIS attempt: if the provider has not answered
    /// by then the screen offers a retry, and the answer is still taken if it
    /// comes afterwards.
    private func loadSharedContent() {
        let attempt = resolver.attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + ExtensionPayloadResolver.deadline) { [weak self] in
            self?.update { $0.deadlineExpired(attempt: attempt) }
        }

        guard let item = extensionContext?.inputItems.first as? NSExtensionItem else {
            update { $0.receive(.nothingShared, sourceTitle: nil) }
            return
        }

        let providers = item.attachments ?? []
        let title = item.attributedContentText?.string
            ?? item.attributedTitle?.string

        // A link over text, wherever it sits among the attachments.
        guard let request = ExtensionPayloadResolver.request(
            providerCount: providers.count,
            accepting: [.url, .text],
            conforms: { providers[$0].hasItemConformingToTypeIdentifier($1) }
        ) else {
            update { $0.receive(.nothingShared, sourceTitle: title) }
            return
        }

        let slot = request.slot
        providers[request.providerIndex].loadItem(forTypeIdentifier: request.typeIdentifier) { [weak self] item, _ in
            let reading = ExtensionPayloadResolver.read(item, as: slot)
            DispatchQueue.main.async {
                self?.update { $0.receive(reading, sourceTitle: title) }
            }
        }
    }

    /// Reports one event to the resolver and redraws if the screen changed.
    private func update(_ event: (inout ExtensionPayloadResolver) -> Bool) {
        if event(&resolver) {
            present()
        }
    }

    /// Try Again on the "couldn't read what was shared" state: the resolver
    /// starts a new attempt and the providers are asked again.
    private func retryLoading() {
        guard resolver.retry() else { return }
        present()
        loadSharedContent()
    }

    private func present() {
        let shareView = ShareView(
            payload: resolver.state,
            session: session,
            onRetry: { [weak self] in self?.retryLoading() },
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
