import Foundation
import Observation
import CoreKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Model

/// Observable model that drives the share-card flow.
///
/// Usage:
/// 1. Construct with a ``ShareCardInput`` and the shared ``SocialRepository``.
/// 2. Call ``prepareAndShare()`` from the share button's action.
/// 3. Observe ``phase`` for loading/error feedback.
/// 4. Bind the sheet to ``shareItems`` — when non-nil, present a ``ShareSheet``
///    and hand its completion to ``shareSheetDidFinish(activityType:completed:)``.
///
/// Rendering a card is not sharing it. Nothing is reported (no share event, no
/// analytics) until the share sheet says the reader completed a share, and then
/// at most once for that share (W1 invariant 19).
///
/// Platform-independent apart from the default renderer, so the share-event
/// rule is testable on the macOS host.
@Observable
@MainActor
public final class ShareCardModel {

    // MARK: Phase

    public enum Phase: Equatable {
        case idle
        case rendering
        case ready
        case error(String)
    }

    // MARK: State

    public private(set) var phase: Phase = .idle
    /// The rendered card ready for sharing. Set after ``prepareAndShare()`` succeeds.
    public private(set) var shareItems: [Any]?

    /// Whether a rendered card is waiting for the share sheet's answer. Set by a
    /// successful render; cleared by the first answer that says the reader
    /// shared, so one share reports at most once.
    private var awaitingShareOutcome = false

    // MARK: Dependencies

    private let input: ShareCardInput
    private let repository: any SocialRepository
    private let analytics: any AnalyticsClient
    private let render: @MainActor () -> Any?

    // MARK: Init

    #if canImport(UIKit)
    /// - Parameters:
    ///   - input: The card content to render.
    ///   - repository: The SocialRepository used to post the share event.
    ///   - analytics: Analytics client for funnel tracking.
    ///   - scale: Render scale. Default 3.0 for crisp 1125×1125 px output.
    public convenience init(
        input: ShareCardInput,
        repository: any SocialRepository,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        scale: CGFloat = 3.0
    ) {
        self.init(
            input: input,
            repository: repository,
            analytics: analytics,
            render: { Self.renderImage(input: input, scale: scale) }
        )
    }
    #endif

    /// A model over an injected renderer, so a test can drive the flow without
    /// UIKit. `render` returns the item to share, or `nil` when rendering failed.
    init(
        input: ShareCardInput,
        repository: any SocialRepository,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        render: @escaping @MainActor () -> Any?
    ) {
        self.input = input
        self.repository = repository
        self.analytics = analytics
        self.render = render
    }

    // MARK: Actions

    /// Renders the share card and stores it in ``shareItems``. Reports nothing:
    /// the reader has not shared anything yet. Safe to call multiple times.
    public func prepareAndShare() async {
        guard phase != .rendering else { return }
        phase = .rendering

        guard let image = render() else {
            phase = .error("Could not render share card.")
            return
        }

        shareItems = [image]
        awaitingShareOutcome = true
        phase = .ready
    }

    /// The share sheet's answer, from `UIActivityViewController`'s completion
    /// handler: the activity's raw type (`UIActivity.ActivityType.rawValue`) and
    /// whether the reader completed it.
    ///
    /// Only a completed share of a rendered card counts, and only once. A share
    /// to a place the route names (``ShareEventDestination``) posts one share
    /// event; any other activity, a cancel, or a second answer posts nothing.
    public func shareSheetDidFinish(activityType: String?, completed: Bool) async {
        guard completed, awaitingShareOutcome else { return }
        awaitingShareOutcome = false
        analytics.track(.share(cardType: input.cardType.rawValue))

        guard let destination = ShareEventDestination(activityType: activityType) else { return }
        // Best effort: the share already happened and nothing on screen claims
        // the event was recorded, so a failed post is not the reader's to retry.
        try? await repository.postShareEvent(cardType: input.cardType, destination: destination)
    }

    /// Resets to idle so the share flow can be triggered again.
    public func reset() {
        phase = .idle
        shareItems = nil
    }

    // MARK: Rendering

    #if canImport(UIKit)
    private static func renderImage(input: ShareCardInput, scale: CGFloat) -> UIImage? {
        let renderer = ImageRenderer(content: ShareCardView(input: input))
        renderer.scale = scale
        return renderer.uiImage
    }
    #endif
}

#if canImport(UIKit)

// MARK: - Share sheet UIKit wrapper

/// A `UIViewControllerRepresentable` that presents `UIActivityViewController`
/// and dismisses when the user finishes sharing.
public struct ShareSheet: UIViewControllerRepresentable {
    public let items: [Any]
    public var onComplete: ((UIActivity.ActivityType?, Bool) -> Void)?

    public init(items: [Any], onComplete: ((UIActivity.ActivityType?, Bool) -> Void)? = nil) {
        self.items = items
        self.onComplete = onComplete
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { activityType, completed, _, _ in
            onComplete?(activityType, completed)
        }
        return controller
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - ShareCardButton convenience view

/// A plug-and-play share button that renders the card and presents the share
/// sheet. Drop it anywhere a share action is needed — no model wiring required.
///
/// ```swift
/// ShareCardButton(input: .streak(days: 14, userName: "Alice", tier: .analyst),
///                 repository: socialRepository) {
///     Label("Share streak", systemImage: "square.and.arrow.up")
/// }
/// ```
public struct ShareCardButton<Label: View>: View {
    @State private var model: ShareCardModel
    @State private var isPresenting = false
    private let label: Label

    public init(
        input: ShareCardInput,
        repository: any SocialRepository,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        @ViewBuilder label: () -> Label
    ) {
        self._model = State(initialValue: ShareCardModel(input: input, repository: repository, analytics: analytics))
        self.label = label()
    }

    public var body: some View {
        Button {
            Task { await triggerShare() }
        } label: {
            label
        }
        .disabled(model.phase == .rendering)
        .sheet(isPresented: $isPresenting, onDismiss: { model.reset() }) {
            if let items = model.shareItems {
                ShareSheet(items: items) { [model] activityType, completed in
                    let activity = activityType?.rawValue
                    Task { await model.shareSheetDidFinish(activityType: activity, completed: completed) }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .onChange(of: model.phase) { _, newPhase in
            if newPhase == .ready {
                isPresenting = true
            }
        }
        .accessibilityLabel("Share")
    }

    private func triggerShare() async {
        await model.prepareAndShare()
    }
}

#endif
