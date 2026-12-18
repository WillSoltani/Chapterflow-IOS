import AuthKit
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

// MARK: - CaptureDestinationState

/// Where a drain may put a capture, or the observed reason there is nowhere.
///
/// An optional destination could not carry this. `nil` meant "signed out" to
/// every caller, and it was returned just as readily for a session that is
/// still opening its account and for one whose scope failed to build — which is
/// how a reader with a live session came to be told, indefinitely, to sign in.
@MainActor
enum CaptureDestinationState {
    /// An account is open and may be written into.
    case ready(CaptureImportDestination)
    /// The session was read as signed out.
    case signedOut
    /// A session exists but its account is not open on this device: preparing,
    /// failed to build, or not yet determined. Not an observation about sign-in.
    case accountNotReady

    /// The reason a capture is held when this is not a destination.
    var heldReason: HeldCapture.Reason? {
        switch self {
        case .ready: return nil
        case .signedOut: return .noSignedInAccount
        case .accountNotReady: return .accountNotReady
        }
    }
}

// MARK: - CaptureMeasurementIdentity

/// The session a capture measurement was taken against.
///
/// A drain is asynchronous; a sign-out is not. The account can change between
/// the moment the outbox is measured and the moment the result is painted, and
/// the two halves have very different protection. The DURABLE half is already
/// safe: every commit runs inside the scope's ``SessionWorkPermit``, so a
/// sign-out landing mid-drain writes nothing into the account that follows. The
/// PRESENTED half had no such guard, so a drain that started under A and
/// returned under B published A's held reasons, A's counts and A's banner onto
/// the screen B is looking at.
///
/// This is the identity of the session the drain measured against. It is taken
/// before the measurement and compared against the live value before the
/// publish; any difference means the measurement describes a session that is
/// over, and a measurement of a session that is over is published NOWHERE. The
/// state the next account sees comes only from a drain run against that
/// account — which the scope activation and the next `.active` transition both
/// ask for, and which the staged rows survive to be measured by, because the
/// import clears nothing it did not confirm.
///
/// The same re-validate-before-publish discipline the reading heartbeat uses:
/// it re-checks its permit on every tick rather than trusting the one the
/// session started with, so account A's reading time is never posted under
/// account B.
struct CaptureMeasurementIdentity: Equatable {
    /// Who the session layer answers with. `.signedIn(A)` and `.signedIn(B)`
    /// are different sessions, and so are signed-out and not-yet-determined —
    /// the three observations ``CaptureDestinationState`` is built on.
    let authState: AuthState
    /// The open scope instance. A sign-out followed by a sign-in back into the
    /// SAME account is a different session, and a measurement taken before that
    /// round trip is no more current than one taken for another account.
    let openScopeID: UUID?
    /// The account a capture could have been written into, or `nil` when there
    /// was none. Separates a scope whose account was not open yet from the same
    /// scope once it is — a held-because-not-ready measurement must not be
    /// painted over an account that has since opened.
    let openAccountFingerprint: String?
}

// MARK: - CaptureMeasurement

/// One drain's result, together with the session it was measured against.
///
/// The pair travels together because publishing the summary without the
/// identity is exactly the defect: a summary alone cannot say whether it is
/// still about anybody.
struct CaptureMeasurement {
    let summary: CaptureImportSummary
    let identity: CaptureMeasurementIdentity
}

extension SessionCoordinator {

    /// The session that a measurement taken right now would be measured
    /// against.
    ///
    /// Reads the same authorities ``captureDestinationState`` does, so an
    /// identity and a destination read back to back describe one moment.
    var captureMeasurementIdentity: CaptureMeasurementIdentity {
        CaptureMeasurementIdentity(
            authState: environment.session.authState,
            openScopeID: activeScopeInstanceID,
            openAccountFingerprint: activeCaptureDestination?.fingerprint
        )
    }
}

// MARK: - Limits

/// What one pass of the import is allowed to cost.
public enum ExtensionCaptureImportLimits {
    /// Captures placed per chunk before the drain yields the main actor.
    ///
    /// The drain runs on `.active` and on the first scope activation, and it is
    /// main-actor work by necessity: the account's store and the work permit
    /// that makes an account switch safe are both main-actor, and
    /// ``SessionWorkPermit/commit(_:_:)`` is non-suspending on purpose. So the
    /// cost is bounded two ways instead. Each chunk is a FIXED number of passes
    /// over the payload — one batched insert and one batched removal, not four
    /// per capture — and between chunks the drain yields, so a foreground
    /// transition is never held for the whole outbox at once.
    public static let maxCapturesPerPass = 25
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
    ///
    /// Chunked: ``ExtensionCaptureImportLimits/maxCapturesPerPass`` captures are
    /// placed inside one permit commit, then the main actor is yielded before
    /// the next chunk. Nothing is left unattempted — the whole outbox is
    /// drained — it is simply not drained in one uninterruptible block.
    func drain(into destination: CaptureDestinationState) async -> CaptureImportSummary {
        let staged = outbox.readForImport()
        var summary = CaptureImportSummary(
            quarantinedRowCount: staged.unreadableRowCount,
            payloadIsUnreadable: staged.payloadIsUnreadable,
            sharedStorageIsUnavailable: staged.storageIsUnavailable
        )
        guard case .ready(let ready) = destination else {
            // No account to write into. Every row is retained and says which of
            // the three observations that was — never "sign in" for a session
            // that is merely still opening.
            let reason = destination.heldReason ?? .accountNotReady
            summary.held = staged.rows.map { HeldCapture(staged: $0, reason: reason) }
            return summary
        }
        let chunks = stride(from: 0, to: staged.rows.count, by: ExtensionCaptureImportLimits.maxCapturesPerPass)
            .map { start in
                Array(staged.rows[start..<min(start + ExtensionCaptureImportLimits.maxCapturesPerPass, staged.rows.count)])
            }
        for (index, chunk) in chunks.enumerated() {
            if index > 0 { await Task.yield() }
            place(chunk, into: ready, confirmedIDs: [], to: &summary)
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
    ) async -> CaptureImportSummary {
        let staged = outbox.readForImport()
        guard let row = staged.rows.first(where: { $0.id == captureID }) else {
            return await drain(into: .ready(destination))
        }
        var confirmed = CaptureImportSummary()
        place([row], into: destination, confirmedIDs: [captureID], to: &confirmed)
        var summary = await drain(into: .ready(destination))

        // The confirmed placement's own outcome, folded in. Discarding it is how
        // the control came to be able to fail in silence: the drain that follows
        // re-classifies the still-staged row as unattributed, so a full inbox,
        // an unreadable one, or a write that did not read back all came back as
        // "Where should these go?" — the row exactly where it was, no reason
        // stated, and the banner that would have said so behind the sheet.
        if let refused = confirmed.held.first(where: { $0.id == captureID }),
           let index = summary.held.firstIndex(where: { $0.id == captureID }) {
            summary.held[index] = refused
        }
        // Counted here only when the drain did not also count it: a placement
        // that committed and could not clear its staged row is one capture, and
        // the drain that found it already held reports it.
        if confirmed.importedCount > 0, !summary.held.contains(where: { $0.id == captureID }) {
            summary.importedCount += confirmed.importedCount
        }
        return summary
    }

    // MARK: - One chunk

    /// Places what this account may claim out of `rows`, in one permit commit,
    /// and records every other row's reason.
    private func place(
        _ rows: [PendingExtensionItem],
        into destination: CaptureImportDestination,
        confirmedIDs: Set<String>,
        to summary: inout CaptureImportSummary
    ) {
        guard !rows.isEmpty else { return }
        // One read of the account's store for the whole chunk, and the answer to
        // a question the attribution gate cannot ask by itself.
        let alreadyHeld = destination.inbox.storedIDs() ?? []
        var reasons: [String: HeldCapture.Reason] = [:]
        var placeable: [PendingExtensionItem] = []

        for row in rows {
            if alreadyHeld.contains(row.id) {
                // This capture is ALREADY in this account's store. Whatever its
                // attribution says, the question "where should this go?" has
                // been answered, and asking it again is how one capture reaches
                // two accounts: the reader confirms it into A, the clear is
                // refused, the next drain re-asks, and answering it while B is
                // signed in commits the same capture into B as well. Fall
                // straight through to the removal retry the row is actually
                // owed.
                placeable.append(row)
                continue
            }
            switch row.attribution {
            case .account(let fingerprint) where fingerprint != destination.fingerprint:
                reasons[row.id] = .capturedForAnotherAccount
            case .unattributed(let reason) where !confirmedIDs.contains(row.id):
                reasons[row.id] = .unattributed(reason)
            default:
                placeable.append(row)
            }
        }

        var durable: Set<String> = []
        if !placeable.isEmpty {
            commit(placeable, into: destination, reasons: &reasons, durable: &durable)
        }

        for row in rows {
            guard let reason = reasons[row.id] else {
                if durable.contains(row.id) { summary.importedCount += 1 }
                continue
            }
            if case .clearFailed = reason {
                // The capture reached the account's store; only the staged row
                // is still there. Both facts are true and both are reported.
                summary.importedCount += 1
            }
            summary.held.append(HeldCapture(staged: row, reason: reason))
        }
    }

    /// Insert, confirm, clear — atomically with respect to the scope closing.
    ///
    /// The permit is what makes an account switch mid-drain safe: a scope that
    /// quiesced between reading the rows and writing them throws here, and they
    /// stay staged for the account they belong to.
    private func commit(
        _ rows: [PendingExtensionItem],
        into destination: CaptureImportDestination,
        reasons: inout [String: HeldCapture.Reason],
        durable: inout Set<String>
    ) {
        let captures = rows.map { ImportedCapture(staged: $0, importedAt: now()) }
        do {
            let ticket = try destination.permit.begin()
            let outcome = try destination.permit.commit(ticket) {
                () -> (reasons: [String: HeldCapture.Reason], durable: Set<String>) in
                var failures: [String: HeldCapture.Reason] = [:]
                var confirmed: [String] = []
                let outcomes = destination.inbox.insert(contentsOf: captures)
                for row in rows {
                    switch outcomes[row.id] {
                    case .imported, .alreadyImported:
                        confirmed.append(row.id)
                    case .failed(let failure):
                        failures[row.id] = .importFailed(failure)
                    case nil:
                        // No outcome for a capture that was submitted. Nothing
                        // measured it stored, so nothing may claim it is.
                        failures[row.id] = .importFailed(.notReadableBack)
                    }
                }
                // Clear only what the store was measured to hold, and only now.
                let removals = outbox.removeImported(ids: confirmed)
                for id in confirmed {
                    switch removals[id] {
                    case .removed, .notStaged:
                        break
                    case .refused(let refusal):
                        failures[id] = .clearFailed(refusal)
                    case nil:
                        failures[id] = .clearFailed(.notConfirmed)
                    }
                }
                return (failures, Set(confirmed))
            }
            reasons.merge(outcome.reasons) { _, new in new }
            durable.formUnion(outcome.durable)
        } catch {
            // The scope closed under this chunk. Not a failure of the captures,
            // and certainly not a placement: the rows are still owed, and they
            // say that rather than telling the reader to sign in.
            for row in rows where reasons[row.id] == nil {
                reasons[row.id] = .scopeClosedMidDrain
            }
        }
    }
}
