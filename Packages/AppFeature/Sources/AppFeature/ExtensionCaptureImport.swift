import CoreKit
import Foundation
import Persistence

// MARK: - CaptureImportDestination

/// The account a staged capture may be imported into right now.
///
/// Assembled only from an ACTIVE matching session scope, so it names an account
/// that is signed in on this device in this environment. There is no anonymous
/// destination and no fallback one: a capture with no account to go to is held,
/// never placed.
@MainActor
struct CaptureImportDestination {
    /// The signed-in account's ``AccountFingerprint`` — the same one-way digest
    /// the extensions stamped their rows with.
    let fingerprint: String
    /// This account's durable capture store.
    let inbox: ImportedCaptureInbox
    /// The scope's work permit. Every commit runs inside it, so a sign-out or an
    /// account switch that lands mid-drain stops the import instead of writing
    /// the previous account's capture into the next account's store.
    let permit: SessionWorkPermit
}

// MARK: - HeldCapture

/// A staged capture the app did not place, and the reason it did not.
///
/// Every one of these still exists in the App Group outbox. None of them is a
/// failure the reader may be left to guess at: the whole point of holding a row
/// rather than dropping it is that it can be shown, explained, and retried.
public struct HeldCapture: Sendable, Equatable, Identifiable {

    /// Why this capture is still waiting.
    public enum Reason: Sendable, Equatable {
        /// No account is signed in on this device, so there is no store to put
        /// it in. Sign-out RETAINS captures — they are the reader's work, not
        /// the session's.
        case noSignedInAccount
        /// Captured while a different account was signed in. It waits for that
        /// account and is never handed to whoever is signed in now.
        case capturedForAnotherAccount
        /// The extension could not name an account when it was captured. Per
        /// D2-EXTENSION-ATTRIBUTION the reader decides where it lands; nothing
        /// assigns it.
        case unattributed(UnattributedCaptureReason)
        /// The import was attempted and refused. The row is kept exactly as it
        /// was, so a retry is the same unit of work rather than a second copy.
        case importFailed(CaptureImportFailure)
        /// The capture IS in the account's store — that write was confirmed —
        /// but the staged row could not be dropped afterwards. The next open
        /// finds it already imported and retries only the removal.
        case clearFailed(ExtensionOutbox.RowRemovalRefusal)
    }

    /// The capture id the extension minted.
    public let id: String
    public let kind: PendingExtensionItem.Kind
    /// The captured content. Shown to the reader so they can recognise it;
    /// never logged.
    public let text: String
    public let sourceTitle: String?
    public let capturedAt: Date
    public let reason: Reason

    /// Whether the reader can choose this capture's destination now.
    public var awaitsConfirmation: Bool {
        if case .unattributed = reason { return true }
        return false
    }

    /// Whether an identical retry is available and would be worth taking.
    public var isRetryable: Bool {
        switch reason {
        case .importFailed, .clearFailed: return true
        case .noSignedInAccount, .capturedForAnotherAccount, .unattributed: return false
        }
    }

    public init(staged: PendingExtensionItem, reason: Reason) {
        self.id = staged.id
        self.kind = staged.kind
        self.text = staged.text
        self.sourceTitle = staged.sourceTitle
        self.capturedAt = staged.createdAt
        self.reason = reason
    }
}

// MARK: - CaptureImportSummary

/// What one drain of the extension outbox actually did.
///
/// Measured, never assumed: `importedCount` counts captures whose presence in
/// the account's store was confirmed by a re-read, and every row that is still
/// staged appears in `held` with the reason it is.
public struct CaptureImportSummary: Sendable, Equatable {
    /// Captures this pass confirmed into the account's store.
    public var importedCount: Int = 0
    /// Rows still staged, each with its reason.
    public var held: [HeldCapture] = []
    /// Elements in the payload this build could not decode into a capture.
    /// Left exactly where they are — quarantined, never rewritten away.
    public var quarantinedRowCount: Int = 0
    /// The whole payload is bytes this build cannot walk. Nothing was read and
    /// nothing was written over it.
    public var payloadIsUnreadable: Bool = false

    /// Whether the drain found nothing at all — a genuinely empty outbox, which
    /// is not the same as an unreadable one.
    public var isEmpty: Bool {
        importedCount == 0 && held.isEmpty && quarantinedRowCount == 0 && !payloadIsUnreadable
    }

    /// Whether anything here is worth putting in front of the reader.
    public var needsAttention: Bool {
        !held.isEmpty || quarantinedRowCount > 0 || payloadIsUnreadable
    }
}

// MARK: - ExtensionCaptureImporter

/// Moves each staged capture into the signed-in account's store, and clears the
/// staged row only once that move is confirmed.
///
/// ### The order, and why it is that order
///
/// Import, confirm, then clear. A process killed anywhere in that sequence
/// leaves the staged row in place, and the next open runs the same sequence
/// again: the destination is keyed by the capture id, so the repeat is refused
/// as already held rather than filed as a second copy. The reverse order —
/// clear, then import — is the bug WP-EXT-02 exists to close; it loses the
/// capture on every kill and on every refusal.
///
/// ### What it will not do
///
/// It will not place a capture stamped for another account, it will not place
/// an unattributed one without the reader saying where it goes, and it will not
/// rewrite a payload it could not fully read. Each of those leaves the row
/// staged and reports why.
@MainActor
struct ExtensionCaptureImporter {

    private let outbox: ExtensionOutbox
    private let now: @MainActor () -> Date

    init(outbox: ExtensionOutbox, now: @escaping @MainActor () -> Date = { Date() }) {
        self.outbox = outbox
        self.now = now
    }

    // MARK: - Drain

    /// Imports everything this account may claim and holds the rest.
    func drain(into destination: CaptureImportDestination?) -> CaptureImportSummary {
        let staged = outbox.readForImport()
        var summary = CaptureImportSummary(
            quarantinedRowCount: staged.unreadableRowCount,
            payloadIsUnreadable: staged.payloadIsUnreadable
        )
        for row in staged.rows {
            apply(place(row, into: destination, confirmed: false), for: row, to: &summary)
        }
        return summary
    }

    /// Imports the one capture the reader confirmed a destination for, then
    /// re-reads so the result reflects the store rather than this call.
    ///
    /// The confirmation is the authority an unattributed row lacks. It applies
    /// to exactly the capture the reader was looking at — never to the rest of
    /// the unattributed rows, which are separate decisions.
    func placeConfirmed(
        captureID: String,
        into destination: CaptureImportDestination
    ) -> CaptureImportSummary {
        let staged = outbox.readForImport()
        guard let row = staged.rows.first(where: { $0.id == captureID }) else {
            return drain(into: destination)
        }
        _ = place(row, into: destination, confirmed: true)
        return drain(into: destination)
    }

    // MARK: - One capture

    /// The outcome of one capture: `nil` when it is fully placed and cleared.
    private func place(
        _ row: PendingExtensionItem,
        into destination: CaptureImportDestination?,
        confirmed: Bool
    ) -> HeldCapture.Reason? {
        guard let destination else { return .noSignedInAccount }
        switch row.attribution {
        case .account(let fingerprint) where fingerprint != destination.fingerprint:
            return .capturedForAnotherAccount
        case .unattributed(let reason) where !confirmed:
            return .unattributed(reason)
        default:
            break
        }
        return commit(row, into: destination)
    }

    /// Insert, confirm, clear — atomically with respect to the scope closing.
    ///
    /// The permit is what makes an account switch mid-drain safe: a scope that
    /// quiesced between reading the row and writing it throws here, and the row
    /// stays staged for the account it belongs to.
    private func commit(
        _ row: PendingExtensionItem,
        into destination: CaptureImportDestination
    ) -> HeldCapture.Reason? {
        let capture = ImportedCapture(staged: row, importedAt: now())
        do {
            let ticket = try destination.permit.begin()
            return try destination.permit.commit(ticket) {
                let outcome = destination.inbox.insert(capture)
                guard outcome.isDurable else {
                    if case .failed(let failure) = outcome {
                        return HeldCapture.Reason.importFailed(failure)
                    }
                    return nil
                }
                switch outbox.removeImported(id: row.id) {
                case .removed, .notStaged:
                    return nil
                case .refused(let refusal):
                    return .clearFailed(refusal)
                }
            }
        } catch {
            // The scope closed under this capture. Not a failure of the
            // capture, and certainly not a placement: the row is still owed.
            return .noSignedInAccount
        }
    }

    /// Folds one capture's outcome into the running summary.
    private func apply(
        _ reason: HeldCapture.Reason?,
        for row: PendingExtensionItem,
        to summary: inout CaptureImportSummary
    ) {
        guard let reason else {
            summary.importedCount += 1
            return
        }
        if case .clearFailed = reason {
            // The capture reached the account's store; only the staged row is
            // still there. Both facts are true and both are reported.
            summary.importedCount += 1
        }
        summary.held.append(HeldCapture(staged: row, reason: reason))
    }
}
