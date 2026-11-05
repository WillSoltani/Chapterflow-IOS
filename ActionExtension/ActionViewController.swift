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
final class ActionViewController: UIViewController {

    private var hostingController: UIHostingController<ActionView>?

    /// The capture-time session (D2-EXTENSION-ATTRIBUTION).
    private lazy var session: CaptureSession = resolveCaptureSession()

    /// What the screen shows, decided by the kit.
    private var resolver = ExtensionPayloadResolver()

    /// The attachments the current attempt read from the host.
    private var attemptProviders: [NSItemProvider] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        present()
        loadSelectedText()
    }

    // MARK: - Text extraction

    /// Asks the host for the selection, once per attempt, under a deadline
    /// armed for that attempt. Every attempt re-reads
    /// `NSExtensionContext.inputItems` and lets the resolver choose its
    /// question, and every reading carries the attempt that asked (V3-10).
    private func loadSelectedText() {
        let attempt = resolver.attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + ExtensionPayloadResolver.deadline) { [weak self] in
            self?.update { $0.deadlineExpired(attempt: attempt) }
        }

        guard let item = extensionContext?.inputItems.first as? NSExtensionItem else {
            report(.nothingShared, attempt: attempt, sourceTitle: nil)
            return
        }

        let providers = item.attachments ?? []
        let sourceTitle = item.attributedTitle?.string
            ?? item.attributedContentText?.string

        // The Action extension takes selected text only (its activation rule
        // is NSExtensionActivationSupportsText), so there is no URL slot to
        // fall back from.
        guard let request = resolver.begin(
            providerCount: providers.count,
            accepting: [.text],
            conforms: { providers[$0].hasItemConformingToTypeIdentifier($1) }
        ) else {
            report(.nothingShared, attempt: attempt, sourceTitle: sourceTitle)
            return
        }
        attemptProviders = providers
        ask(request, attempt: attempt, sourceTitle: sourceTitle)
    }

    /// Loads one question of `attempt` from the providers that attempt read.
    private func ask(_ request: ExtensionPayloadRequest, attempt: Int, sourceTitle: String?) {
        guard attempt == resolver.attempt, attemptProviders.indices.contains(request.providerIndex) else { return }
        let slot = request.slot
        attemptProviders[request.providerIndex].loadItem(forTypeIdentifier: request.typeIdentifier) { [weak self] itemValue, _ in
            let reading = ExtensionPayloadResolver.read(itemValue, as: slot)
            DispatchQueue.main.async {
                self?.report(reading, attempt: attempt, sourceTitle: sourceTitle)
            }
        }
    }

    /// Reports a reading of `attempt` to the resolver, redraws if the screen
    /// changed, and asks the attempt's next question if it names one.
    private func report(_ reading: ExtensionPayloadReading, attempt: Int, sourceTitle: String?) {
        let outcome = resolver.receive(reading, attempt: attempt, sourceTitle: sourceTitle)
        if outcome.changed {
            present()
        }
        if let next = outcome.next {
            ask(next, attempt: attempt, sourceTitle: sourceTitle)
        }
    }

    /// Reports one event to the resolver and redraws if the screen changed.
    private func update(_ event: (inout ExtensionPayloadResolver) -> Bool) {
        if event(&resolver) {
            present()
        }
    }

    /// Try Again on the "couldn't read what was shared" state: the resolver
    /// starts a new attempt, the host's input items are read again, and the
    /// resolver chooses that attempt's question.
    private func retryLoading() {
        guard resolver.retry() else { return }
        present()
        loadSelectedText()
    }

    private func present() {
        let actionView = ActionView(
            payload: resolver.state,
            session: session,
            onRetry: { [weak self] in self?.retryLoading() },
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
