import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// Root view controller for the Action Extension ("Ask ChapterFlow about this").
///
/// Reads the selected text from the action's `NSExtensionItem` payload and embeds
/// `ActionView` (SwiftUI) via `UIHostingController`.
/// Never imports or opens the main SwiftData store (RF4).
///
/// The order matters: `ActionView` stages the question and only then calls
/// back here to open the app. This controller no longer writes anything, so
/// there is no path on which the app is opened for a question the outbox did
/// not keep.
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
            onStaged: { [weak self] query in self?.openApp(query: query) },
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

    /// Opens the main app on a question that is already staged.
    ///
    /// Be exact about what this does today, because the screen is worded from
    /// it: `DeepLink` has no `ask` route, so `chapterflow://ask?text=…` parses as
    /// `.unknown` and the app simply opens where it would have opened anyway.
    /// The copy of record is the outbox row, which is why a link the system
    /// refuses to open loses nothing — and why no copy here says the question
    /// will be waiting on screen. When a route exists to receive it, this is
    /// where it arrives.
    private func openApp(query: String) {
        var urlString = "chapterflow://home"
        if !query.isEmpty,
           let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            urlString = "chapterflow://ask?text=\(encoded)"
        }

        guard let url = URL(string: urlString) else {
            dismissExtension()
            return
        }
        extensionContext?.open(url) { [weak self] _ in
            // The completion arrives off the main actor; the dismissal is UI.
            DispatchQueue.main.async { self?.dismissExtension() }
        }
    }

    private func dismissExtension() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
