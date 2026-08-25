import SwiftUI

// MARK: - SharedCapture

/// What the host app handed this extension.
struct SharedCapture: Equatable {
    var text: String?
    var url: String?
    var sourceTitle: String?

    /// The payload actually saved: the shared text, or the shared link.
    var primaryContent: String { text ?? url ?? "" }

    var kind: ExtensionItem.Kind { url != nil ? .link : .text }

    /// True when the host handed over nothing this extension can save.
    var isEmpty: Bool {
        primaryContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - ShareView

/// The SwiftUI content of the Share Extension.
///
/// The one rule this screen exists to keep: it says "Saved" only after
/// ``commitToOutbox(_:)`` reported the row staged and read back out of the
/// shared outbox. A refused write is shown as a refusal, with the reason and a
/// retry, because the reader still has the source in front of them and can act
/// on the truth.
///
/// Signing in is not required to capture. A capture made while no account can
/// be named is staged as explicitly unattributed rather than dropped or handed
/// to whoever signs in next (D2-EXTENSION-ATTRIBUTION).
///
/// The destination sentence is held to the same rule as the "Saved" one. This
/// build stages a row and nothing places it: the only production consumer of the
/// outbox keeps the rows for WP-EXT-02 to attribute and shows nothing. So the
/// screen says where the capture IS — held on this device — and does not name a
/// Notebook entry or a question on the next open, neither of which happens.
/// `ExtensionCopyGuardTests` fails if this copy outruns the app again, and fails
/// again when the importer lands and the sentence becomes sayable.
struct ShareView: View {

    // MARK: - Phase

    enum Phase: Equatable {
        case composing
        case saved
        case failed(ExtensionCaptureFailure)
    }

    // MARK: - Input

    /// `nil` while the host's payload is still being read.
    let capture: SharedCapture?
    /// Resolved once for this extension launch — the capture-time session.
    let session: CaptureSession
    let onFinish: () -> Void
    let onCancel: () -> Void

    // MARK: - State

    @State private var noteText: String = ""
    @State private var phase: Phase = .composing
    /// One capture, one id, for the life of this launch: a second tap on Save
    /// stages the same row rather than a second copy of the reader's work.
    @State private var captureID: String = UUID().uuidString

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: - Body

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Save to ChapterFlow")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbarContent }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let capture {
            if capture.isEmpty {
                emptyBody
            } else {
                switch phase {
                case .composing: composeBody(capture)
                case .saved: savedBody
                case .failed(let failure): failedBody(failure)
                }
            }
        } else {
            loadingBody
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", action: onCancel)
        }
        if phase == .saved {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: onFinish).fontWeight(.semibold)
            }
        } else if let capture, !capture.isEmpty, phase == .composing {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save(capture) }.fontWeight(.semibold)
            }
        }
    }

    // MARK: - Loading

    private var loadingBody: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Reading what you shared…").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Empty

    private var emptyBody: some View {
        statusBody(
            symbol: "tray",
            tint: .secondary,
            title: Text("Nothing to save"),
            detail: Text("ChapterFlow didn't receive any text or link to save.")
        )
    }

    // MARK: - Compose

    private func composeBody(_ capture: SharedCapture) -> some View {
        Form {
            Section {
                previewRow(capture)
            }
            Section("Add a note (optional)") {
                TextField("Your thoughts…", text: $noteText, axis: .vertical)
                    .lineLimit(3...6)
                    .accessibilityLabel("Note")
            }
            Section {
                destinationNote
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func previewRow(_ capture: SharedCapture) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: capture.kind == .link ? "link" : "text.quote")
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                if let title = capture.sourceTitle, !title.isEmpty {
                    Text(title)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(capture.primaryContent)
                    .font(.body)
                    .lineLimit(5)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Saved

    private var savedBody: some View {
        statusBody(
            symbol: "checkmark.circle.fill",
            tint: .green,
            title: Text("Saved"),
            detail: destinationNote
        )
    }

    // MARK: - Failed

    private func failedBody(_ failure: ExtensionCaptureFailure) -> some View {
        VStack(spacing: 20) {
            statusBody(
                symbol: "exclamationmark.triangle.fill",
                tint: .orange,
                title: Text("Not saved"),
                detail: failureDetail(failure)
            )
            if let capture, !capture.isEmpty {
                Button("Try Again") { save(capture) }
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 32)
            }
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

    /// Where this capture IS, in the same words before and after saving.
    ///
    /// Present tense on purpose. The row is committed to the App Group outbox on
    /// this device and re-read; that much is measured. Where it goes afterwards
    /// is the app's business and the app does not yet do it, so this says the
    /// part that is true and stops.
    ///
    /// Every unattributed reason gets the same sentence because they are the
    /// same fact to a reader: no account could be named. In particular an absent
    /// published fingerprint is NOT a reader who is signed out — the extension
    /// cannot observe sign-in state at all (D2-AUTH-KEYCHAIN) — so it is never
    /// reported as one.
    @ViewBuilder
    private var destinationNote: some View {
        switch session.attribution {
        case .account:
            Text("ChapterFlow is holding it on this device for the account signed in here, until it can place it.")
        case .unattributed:
            Text("ChapterFlow couldn't tell which account is signed in, so it's holding this capture on this device rather than filing it under the wrong account.")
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

    // MARK: - Save

    /// Stages the capture and moves to whichever phase the outbox reported.
    ///
    /// Synchronous by design: there is no window here in which the process can
    /// be terminated between showing a confirmation and writing the row,
    /// because the row is written first and the confirmation is drawn from what
    /// the store gave back.
    private func save(_ capture: SharedCapture) {
        let trimmedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = ExtensionItem(
            id: captureID,
            kind: capture.kind,
            text: capture.primaryContent,
            userNote: trimmedNote.isEmpty ? nil : trimmedNote,
            sourceTitle: capture.sourceTitle,
            sourceURL: capture.url,
            createdAt: Date(),
            attribution: session.attribution
        )

        let outcome = commitToOutbox(item)
        let next: Phase
        switch outcome {
        case .committed, .alreadyCommitted:
            next = .saved
        case .notCommitted(let failure):
            next = .failed(failure)
        }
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

#Preview("Composing — text") {
    ShareView(
        capture: SharedCapture(
            text: "The key to great habits is starting with an identity, not a goal.",
            url: nil,
            sourceTitle: "Safari"
        ),
        session: previewSignedInSession,
        onFinish: {},
        onCancel: {}
    )
}

#Preview("Composing — no published identity") {
    ShareView(
        capture: SharedCapture(
            text: nil,
            url: "https://example.com/article",
            sourceTitle: "Example Article"
        ),
        session: CaptureSession(attribution: .unattributed(.noPublishedIdentity)),
        onFinish: {},
        onCancel: {}
    )
}

#Preview("Still reading the shared item") {
    ShareView(capture: nil, session: previewSignedInSession, onFinish: {}, onCancel: {})
}

#Preview("Nothing shared") {
    ShareView(
        capture: SharedCapture(text: nil, url: nil, sourceTitle: nil),
        session: previewSignedInSession,
        onFinish: {},
        onCancel: {}
    )
}
