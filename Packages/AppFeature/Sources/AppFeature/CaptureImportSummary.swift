import Foundation
import Persistence

// MARK: - HeldCapture

/// A staged capture the app did not place, and the reason it did not.
///
/// Every one of these still exists in the App Group outbox. None of them is a
/// failure the reader may be left to guess at: the whole point of holding a row
/// rather than dropping it is that it can be shown, explained, and retried.
public struct HeldCapture: Sendable, Equatable, Identifiable {

    /// Why this capture is still waiting.
    ///
    /// Four of these used to be one. `noSignedInAccount` was returned whenever
    /// there was no destination — which is true when the reader is signed out,
    /// and equally true while a session is still opening its account, and
    /// PERSISTENTLY true for a valid session whose scope failed to build. The
    /// screen then told a reader with a live session to sign in, indefinitely.
    /// That is the same inference ``UnattributedCaptureReason/noPublishedIdentity``
    /// is documented at length for refusing to make, one file away. Each case
    /// here now names what was actually observed.
    public enum Reason: Sendable, Equatable {
        /// The session was READ as signed out. Sign-out RETAINS captures — they
        /// are the reader's work, not the session's — so they wait here for a
        /// sign-in.
        case noSignedInAccount
        /// A session exists but its account is not open on this device yet: the
        /// scope is still preparing, or it failed to build, or the session state
        /// has not been determined. Nothing here says the reader is signed out,
        /// because nothing observed that.
        case accountNotReady
        /// The account's scope closed while the drain was running — a sign-out
        /// or an account switch landing mid-import. The row was not placed, and
        /// deliberately so: the alternative is writing one account's capture
        /// into the next account's store.
        case scopeClosedMidDrain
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

    /// Whether this capture's own words may be put in front of whoever is
    /// looking at the screen right now.
    ///
    /// The import machinery is careful never to WRITE a capture into the wrong
    /// account's store. Nothing used to consider DISPLAY, and holding a row is
    /// not the same as hiding it: the captures screen rendered `text` and
    /// `sourceTitle` for EVERY held group, so the §15 matrix row "account A →
    /// sign out → account B" ended with B reading A's passage under a heading
    /// that said, correctly, that it belonged to somebody else. A row held
    /// because no account is open leaked the same way, and more widely — a
    /// drain with no destination holds every staged row regardless of who
    /// captured it.
    ///
    /// So content is shown only where this pass ESTABLISHED that the capture is
    /// the looking account's to see:
    ///
    /// - ``Reason/importFailed`` and ``Reason/clearFailed`` are produced only
    ///   inside a commit into an open account, for rows that passed the
    ///   attribution gate or were already in that account's own store.
    /// - ``Reason/unattributed`` is produced only against an open account too,
    ///   and it is the one state whose whole purpose is a decision the reader
    ///   cannot make blind (D2-EXTENSION-ATTRIBUTION). Nothing observed an
    ///   account for it, so nothing can withhold it from one.
    ///
    /// Everything else is counted and explained, never quoted:
    ///
    /// - ``Reason/capturedForAnotherAccount`` is, by its own definition, not
    ///   this reader's.
    /// - ``Reason/noSignedInAccount`` and ``Reason/accountNotReady`` are held
    ///   with no account open at all, so no attribution was ever compared.
    /// - ``Reason/scopeClosedMidDrain`` is held because the account changed
    ///   underneath the import — the reader on screen may be the next one.
    public var mayShowContent: Bool {
        switch reason {
        case .unattributed, .importFailed, .clearFailed:
            return true
        case .noSignedInAccount, .accountNotReady, .scopeClosedMidDrain, .capturedForAnotherAccount:
            return false
        }
    }

    /// Whether an identical retry is available and would be worth taking.
    ///
    /// Not every import failure qualifies. `.importFailed(.inboxUnreadable)`
    /// said `true` here, which put a "Try Again" button under a capture whose
    /// retry re-reads the same undecodable bytes and refuses for the same
    /// reason — a control guaranteed to fail on every tap, forever. See
    /// ``CaptureImportFailure/isRetryableNow``.
    public var isRetryable: Bool {
        switch reason {
        case .importFailed(let failure): return failure.isRetryableNow
        case .clearFailed, .scopeClosedMidDrain: return true
        case .noSignedInAccount, .accountNotReady, .capturedForAnotherAccount, .unattributed:
            return false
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
    /// This process could not address the App Group at all, so this drain read
    /// NOTHING — not the rows, and not their absence.
    ///
    /// Distinct from every other field for the reason the screen depends on: a
    /// summary that reported it as an empty outbox would put "Nothing captured
    /// yet" in front of a reader the share sheet told "Saved" minutes earlier.
    public var sharedStorageIsUnavailable: Bool = false

    /// Whether the drain found nothing at all — a genuinely empty outbox, which
    /// is not the same as an unreadable or an unreachable one.
    public var isEmpty: Bool {
        importedCount == 0
            && held.isEmpty
            && quarantinedRowCount == 0
            && !payloadIsUnreadable
            && !sharedStorageIsUnavailable
    }

    /// Whether anything here is worth putting in front of the reader.
    public var needsAttention: Bool {
        !held.isEmpty || quarantinedRowCount > 0 || payloadIsUnreadable || sharedStorageIsUnavailable
    }
}
