import SwiftUI

// MARK: - AskCapture

/// The passage the host app handed this extension.
struct AskCapture: Equatable {
    var text: String?
    var sourceTitle: String?

    var query: String {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isEmpty: Bool { query.isEmpty }
}

// MARK: - ActionView

/// The SwiftUI content of the Action Extension, which saves the selected
/// question to the reader's ChapterFlow captures.
///
/// It saves; it does not ask. Ask-the-Book is book-scoped and runs only in the
/// app, and a question selected in another app carries no book, so the
/// screen promises the save and nothing after it.
///
/// The extension closes only after ``commitToOutbox(_:)`` reported the question
/// staged and read back out of the shared outbox. Closing first and staging
/// afterwards is how a question could be acknowledged and then never arrive;
/// here a refused write keeps the reader on this screen with the reason and a
/// retry.
///
/// A question captured while no account can be named is staged as explicitly
/// unattributed (D2-EXTENSION-ATTRIBUTION) and is never handed to whoever signs
/// in next.
///
/// The screen says where the question goes — staged on this device, then added
/// to the reader's captures when the app next opens and imports it — and
/// nothing more: not that it is in the account, and not that it is in a
/// Notebook. `ExtensionCopyGuardTests` holds the copy to that, in both
/// directions.
struct ActionView: View {

    // MARK: - Phase

    enum Phase: Equatable {
        case composing
        /// The outbox confirmed the row; the extension is closing.
        case closing
        case failed(ExtensionCaptureFailure)
    }

    // MARK: - Input

    /// `nil` while the host's selection is still being read.
    let capture: AskCapture?
    /// Resolved once for this extension launch — the capture-time session.
    let session: CaptureSession
    /// Called once, and only once the outbox has confirmed the row by reading
    /// it back.
    let onStaged: () -> Void
    let onCancel: () -> Void

    // MARK: - State

    @State private var phase: Phase = .composing
    /// One question, one id: a second tap stages the same row, not a second.
    @State private var captureID: String = UUID().uuidString

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: - Body

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Save Question")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let capture {
            if capture.isEmpty {
                emptyBody
            } else {
                switch phase {
                case .composing, .closing: composeBody(capture)
                case .failed(let failure): failedBody(failure, capture)
                }
            }
        } else {
            loadingBody
        }
    }

    // MARK: - Loading

    private var loadingBody: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Reading your selection…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Empty

    private var emptyBody: some View {
        statusBody(
            symbol: "text.quote",
            tint: .secondary,
            title: Text("No text selected"),
            detail: Text("Select a passage and try again — there's nothing here to save.")
        )
    }

    // MARK: - Compose

    private func composeBody(_ capture: AskCapture) -> some View {
        Form {
            Section {
                selectionPreview(capture)
            } header: {
                Text("Selected text")
            }

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("ChapterFlow keeps this question with your other captures so you don't lose it.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Button { stage(capture) } label: {
                        HStack {
                            if phase == .closing {
                                ProgressView()
                            } else {
                                Image(systemName: "tray.and.arrow.down")
                            }
                            Text("Save to Captures").fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(phase == .closing)

                    destinationNote
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func selectionPreview(_ capture: AskCapture) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = capture.sourceTitle, !title.isEmpty {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(capture.query)
                .font(.body)
                .lineLimit(8)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Failed

    private func failedBody(_ failure: ExtensionCaptureFailure, _ capture: AskCapture) -> some View {
        VStack(spacing: 20) {
            statusBody(
                symbol: "exclamationmark.triangle.fill",
                tint: .orange,
                title: Text("Not saved"),
                detail: failureDetail(failure)
            )
            Button("Try Again") { stage(capture) }
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
                .buttonStyle(.plain)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func failureDetail(_ failure: ExtensionCaptureFailure) -> some View {
        switch failure {
        case .sharedStorageUnavailable:
            Text("ChapterFlow couldn't reach its shared storage, so nothing was kept.")
        case .captureTooLarge:
            Text("This selection is too large to save. Share a shorter passage.")
        case .outboxFull:
            Text("ChapterFlow is already holding as many saved items as it can, so this one wasn't kept.")
        case .outboxTooLarge:
            Text("The items already saved here leave no room for this one, so it wasn't kept.")
        case .stagedRowsUnreadable:
            Text("ChapterFlow couldn't read the items already saved on this device, so it left them alone. Nothing new was kept.")
        case .encodingFailed:
            Text("This item couldn't be prepared for saving, so nothing was kept.")
        case .notReadableBack:
            Text("The save didn't stick — nothing was kept. Try again.")
        }
    }

    // MARK: - Destination

    /// Where this question goes, in the same words before and after staging.
    ///
    /// The same sentences the Share extension uses: the row is committed to the
    /// App Group outbox on this device and read back, which is measured here,
    /// and the app imports it into the account's captures on the next open
    /// (WP-EXT-02) or asks where it belongs. An absent published fingerprint is
    /// not a reader who is signed out — this process cannot see sign-in state
    /// (D2-AUTH-KEYCHAIN) — so it is never described as one.
    @ViewBuilder
    private var destinationNote: some View {
        switch session.attribution {
        case .account:
            Text("ChapterFlow will add it to your captures the next time you open the app.")
        case .unattributed:
            Text("ChapterFlow couldn't tell which account is signed in, so it's holding this capture on this device and will ask where it belongs the next time you open the app.")
        }
    }

    // MARK: - Status scaffold

    private func statusBody(
        symbol: String,
        tint: Color,
        title: Text,
        detail: some View
    ) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(tint)
            title.font(.headline)
            detail
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Stage

    /// Stages the question, and closes ONLY once the outbox confirmed it.
    private func stage(_ capture: AskCapture) {
        let item = ExtensionItem(
            id: captureID,
            kind: .askQuery,
            text: capture.query,
            userNote: nil,
            sourceTitle: capture.sourceTitle,
            sourceURL: nil,
            createdAt: Date(),
            attribution: session.attribution
        )

        let outcome = commitToOutbox(item)
        switch outcome {
        case .committed, .alreadyCommitted:
            setPhase(.closing)
            onStaged()
        case .notCommitted(let failure):
            setPhase(.failed(failure))
        }
    }

    private func setPhase(_ next: Phase) {
        if reduceMotion {
            phase = next
        } else {
            withAnimation { phase = next }
        }
    }
}

// MARK: - Previews

private let previewSignedInSession = CaptureSession(
    attribution: .account(fingerprint: String(repeating: "a", count: 64))
)

#Preview("With a selection") {
    ActionView(
        capture: AskCapture(
            text: "Atomic habits are the compound interest of self-improvement.",
            sourceTitle: "James Clear — Atomic Habits"
        ),
        session: previewSignedInSession,
        onStaged: {},
        onCancel: {}
    )
}

#Preview("No published identity") {
    ActionView(
        capture: AskCapture(text: "What makes a habit stick?", sourceTitle: nil),
        session: CaptureSession(attribution: .unattributed(.noPublishedIdentity)),
        onStaged: {},
        onCancel: {}
    )
}

#Preview("Still reading the selection") {
    ActionView(capture: nil, session: previewSignedInSession, onStaged: {}, onCancel: {})
}

#Preview("Nothing selected") {
    ActionView(
        capture: AskCapture(text: nil, sourceTitle: nil),
        session: previewSignedInSession,
        onStaged: {},
        onCancel: {}
    )
}
