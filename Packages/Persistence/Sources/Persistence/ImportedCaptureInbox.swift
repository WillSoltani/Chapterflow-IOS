import Foundation

// MARK: - ImportedCapture

/// A capture that reached the signed-in account's own storage.
///
/// The staged row it came from lives in the App Group, where both extensions
/// and every widget can read it and where it carries no account of its own.
/// Importing is the move out of that shared container into the account's
/// durable, erasable, account-prefixed store — the first point at which the
/// capture is the reader's rather than the device's.
///
/// ``id`` is the capture id the extension minted, carried across unchanged. It
/// is the idempotency key: an import that committed and was killed before it
/// could clear the staged row runs again on the next open and is refused as
/// already present, so a resumed drain never doubles a reader's work.
public struct ImportedCapture: Codable, Sendable, Equatable, Identifiable {
    /// The capture id minted by the extension. Stable across retries.
    public let id: String
    public let kind: PendingExtensionItem.Kind
    /// The captured passage, link or question.
    public let text: String
    /// What the reader typed in the extension sheet, if anything.
    public let userNote: String?
    public let sourceTitle: String?
    public let sourceURL: String?
    /// When the extension staged it.
    public let capturedAt: Date
    /// When this device moved it into the account's store.
    public let importedAt: Date

    public init(
        id: String,
        kind: PendingExtensionItem.Kind,
        text: String,
        userNote: String? = nil,
        sourceTitle: String? = nil,
        sourceURL: String? = nil,
        capturedAt: Date,
        importedAt: Date
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.userNote = userNote
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.capturedAt = capturedAt
        self.importedAt = importedAt
    }

    /// The account-owned form of a staged row.
    public init(staged: PendingExtensionItem, importedAt: Date = Date()) {
        self.init(
            id: staged.id,
            kind: staged.kind,
            text: staged.text,
            userNote: staged.userNote,
            sourceTitle: staged.sourceTitle,
            sourceURL: staged.sourceURL,
            capturedAt: staged.createdAt,
            importedAt: importedAt
        )
    }
}

// MARK: - Limits

/// What one account's capture inbox will hold.
///
/// A ceiling that REFUSES rather than evicts. Evicting the oldest capture to
/// make room would delete a unit of the reader's work that an extension already
/// reported saved, on a device where nothing ever told them it was at risk. A
/// refusal instead leaves the staged row where it is, owed and visible, and the
/// reader is told the inbox is full.
public enum ImportedCaptureLimits {
    /// How many captures one account may hold at once.
    public static let maxCaptures = 500
    /// The encoded ceiling for the whole inbox.
    public static let maxInboxBytes = 4 * 1024 * 1024
}

// MARK: - Outcome

/// Why a capture did not reach the account's store.
public enum CaptureImportFailure: String, Sendable, Equatable, CaseIterable {
    /// ``ImportedCaptureLimits/maxCaptures`` are already held.
    case inboxFull
    /// Adding this capture would push the inbox past
    /// ``ImportedCaptureLimits/maxInboxBytes``.
    case inboxTooLarge
    /// The inbox holds bytes this build cannot decode. Rewriting it would take
    /// the captures already in it, so nothing is written.
    case inboxUnreadable
    /// The capture could not be encoded.
    case encodingFailed
    /// The store took the write and a re-read did not find the capture. The
    /// only honest reading of that is that it is not kept.
    case notReadableBack
}

extension CaptureImportFailure {

    /// Whether an identical retry, taken now, could land any differently.
    ///
    /// The reason this is a property and not `true`: the captures screen puts a
    /// "Try Again" button under any held capture whose reason says it is
    /// retryable, and for ``inboxUnreadable`` that button could never once
    /// succeed. The account's stored captures are bytes this build cannot
    /// decode; a retry re-reads the same bytes, refuses for the same reason, and
    /// nothing on any screen can repair them — so offering the control would be
    /// offering a control that does nothing, forever.
    ///
    /// ``inboxFull`` and ``inboxTooLarge`` ARE retryable, but only because the
    /// reader can now make room: ``ImportedCaptureInbox/remove(id:)`` is wired
    /// to a delete affordance on the captures screen. Before it was, this was
    /// the same futile control by a different name.
    public var isRetryableNow: Bool {
        switch self {
        case .inboxFull, .inboxTooLarge, .encodingFailed, .notReadableBack: return true
        case .inboxUnreadable: return false
        }
    }
}

// MARK: - Removal

/// What a removal attempt did.
///
/// Separate cases rather than a `Bool` for the reason the whole seam exists: a
/// removal the store refused must not read the same as one it took, or the
/// screen redraws without a capture that is still there.
public enum ImportedCaptureRemovalOutcome: Sendable, Equatable {
    /// The capture is gone, and a re-read confirmed its absence.
    case removed
    /// No capture with that id is held. Nothing was written.
    case notHeld
    /// The inbox holds bytes this build cannot decode. Rewriting it would take
    /// the captures already in it, so nothing is written — the same refusal
    /// ``CaptureImportFailure/inboxUnreadable`` states for a write.
    case inboxUnreadable
    /// The rewrite was attempted and the capture is still readable back. The
    /// only honest reading of that is that it was not removed.
    case notRemoved
}

/// What an import attempt did.
public enum CaptureImportOutcome: Sendable, Equatable {
    /// The capture is in the account's store and a re-read found it there.
    case imported
    /// A capture with this id is already held. A resumed drain lands here; it
    /// is the same unit of work, not a second one.
    case alreadyImported
    /// Nothing was stored, for this reason. The staged row is still owed.
    case failed(CaptureImportFailure)

    /// Whether the staged row this came from may now be dropped.
    ///
    /// True only when the account's store is measured to hold the capture —
    /// which is the whole rule this type exists to carry, because the caller
    /// that clears the outbox must never infer it from "no error was thrown".
    public var isDurable: Bool {
        self == .imported || self == .alreadyImported
    }
}

// MARK: - ImportedCaptureInbox

/// The captures one account holds on this device.
///
/// Backed by the account-prefixed ``KeyValueStore`` the session composition root
/// builds (`account.<storageNamespace>.`), so it is isolated from every other
/// account on the device by construction and swept by ``AccountDefaultsPurge``
/// with the rest of the account's keys when the account is erased —
/// ``AccountLocalStore/accountDefaults``.
///
/// Signing out does not touch it. These are captures the reader made; they are
/// owed to the account, not to the session, and they are still owed when it
/// signs back in.
/// Not `Sendable`: ``KeyValueStore`` holds a `JSONEncoder`/`JSONDecoder` pair
/// that is not. The inbox is used from the main actor, where the drain runs, so
/// the alternative would be an `@unchecked` hatch bought for nothing.
public struct ImportedCaptureInbox {

    /// The key under the account prefix. Part of the durable address: renaming
    /// it orphans every capture already stored.
    public static let storeKey = "extensions.imported-captures"

    private let store: KeyValueStore

    /// - Parameter store: an ACCOUNT-PREFIXED key-value store. Handing an
    ///   unprefixed one would put one reader's captures where the next account
    ///   on the device can read them.
    public init(store: KeyValueStore) {
        self.store = store
    }

    // MARK: - Reading

    /// Every capture held, newest first.
    ///
    /// An inbox that was never written and one this build cannot decode both
    /// read as empty here; a caller that is about to REWRITE the value must use
    /// ``stored()`` and refuse instead, or it will overwrite captures it could
    /// not see.
    public func all() -> [ImportedCapture] {
        (stored() ?? []).sorted { $0.importedAt > $1.importedAt }
    }

    /// The stored captures, or `nil` when bytes are stored that this build
    /// cannot decode. NOT the same as none.
    func stored() -> [ImportedCapture]? {
        guard store.contains(Self.storeKey) else { return [] }
        return store.value([ImportedCapture].self, forKey: Self.storeKey)
    }

    /// Whether this capture id is already held.
    public func contains(id: String) -> Bool {
        (stored() ?? []).contains { $0.id == id }
    }

    /// Every capture id held, or `nil` when the stored bytes cannot be decoded.
    ///
    /// One decode answers the membership question for a whole batch. The
    /// importer needs it BEFORE it classifies a row: a capture already in this
    /// account's store must not be re-asked about, whatever its attribution
    /// says, or one capture can be placed into a second account.
    public func storedIDs() -> Set<String>? {
        guard let stored = stored() else { return nil }
        return Set(stored.map(\.id))
    }

    // MARK: - Writing

    /// Stores `capture` and reports whether a re-read found it there.
    ///
    /// The re-read is the point. The caller's next act is to delete the staged
    /// row this capture came from, and it may only do that on evidence that the
    /// account's store holds the capture — not on the strength of a `set` that
    /// returned.
    public func insert(_ capture: ImportedCapture) -> CaptureImportOutcome {
        insert(contentsOf: [capture])[capture.id] ?? .failed(.notReadableBack)
    }

    /// Stores every capture that fits, in ONE rewrite, and reports each one's
    /// outcome from a single re-read.
    ///
    /// Same contract as ``insert(_:)``, answered per id, and it exists for a
    /// cost reason. Inserting one at a time decoded the stored value, encoded
    /// the whole inbox to measure it, encoded it AGAIN to write it, and decoded
    /// it once more to confirm — four full passes over a value bounded at
    /// ``ImportedCaptureLimits/maxInboxBytes`` (4 MB), per capture, on the main
    /// actor, during a foreground transition. This is two decodes and one
    /// encode for the whole batch, whatever its size.
    ///
    /// Nothing about the honesty rule changes: `imported` is still said only
    /// where the RE-READ found that capture, and a caller may still drop a
    /// staged row only for an outcome whose ``CaptureImportOutcome/isDurable``
    /// is true.
    public func insert(contentsOf captures: [ImportedCapture]) -> [String: CaptureImportOutcome] {
        guard !captures.isEmpty else { return [:] }
        guard let existing = stored() else {
            return Dictionary(
                uniqueKeysWithValues: captures.map { ($0.id, .failed(.inboxUnreadable)) }
            )
        }

        var outcome: [String: CaptureImportOutcome] = [:]
        var held = Set(existing.map(\.id))
        var accepted: [ImportedCapture] = []
        let encoder = JSONEncoder()
        // The stored bytes, not a re-encoding of them: the value was written
        // from this same encoder, so its size is already on disk to be read.
        var projectedBytes = store.data(forKey: Self.storeKey)?.count ?? 2

        for capture in captures {
            if held.contains(capture.id) {
                // Already held. Deliberately NOT overwritten: the stored copy is
                // the one whose durability was confirmed, and re-writing it would
                // put a second unconfirmed write between the reader and their work.
                outcome[capture.id] = .alreadyImported
                continue
            }
            guard existing.count + accepted.count < ImportedCaptureLimits.maxCaptures else {
                outcome[capture.id] = .failed(.inboxFull)
                continue
            }
            guard let row = try? encoder.encode(capture) else {
                outcome[capture.id] = .failed(.encodingFailed)
                continue
            }
            // The row's own bytes plus the separator the array needs for it. An
            // over-estimate by at most one byte on an empty inbox, which errs
            // toward refusing rather than toward writing past the ceiling.
            guard projectedBytes + row.count + 1 <= ImportedCaptureLimits.maxInboxBytes else {
                outcome[capture.id] = .failed(.inboxTooLarge)
                continue
            }
            projectedBytes += row.count + 1
            accepted.append(capture)
            held.insert(capture.id)
        }
        guard !accepted.isEmpty else { return outcome }

        let next = existing + accepted
        guard let payload = try? encoder.encode(next) else {
            for capture in accepted { outcome[capture.id] = .failed(.encodingFailed) }
            return outcome
        }
        // The measured bytes, after the estimate. The estimate decides WHICH
        // captures are attempted; this decides whether the write may happen at
        // all, and it is the one the ceiling is actually stated in.
        guard payload.count <= ImportedCaptureLimits.maxInboxBytes else {
            for capture in accepted { outcome[capture.id] = .failed(.inboxTooLarge) }
            return outcome
        }
        store.setData(payload, forKey: Self.storeKey)

        // Confirm from the store, once, for the whole batch. A capture the
        // re-read does not find is not kept, whatever the write returned.
        let confirmed = Set((stored() ?? []).map(\.id))
        for capture in accepted {
            outcome[capture.id] = confirmed.contains(capture.id) ? .imported : .failed(.notReadableBack)
        }
        return outcome
    }

    // MARK: - Removing

    /// Drops one capture, and reports whether a re-read confirmed it gone.
    ///
    /// The inbox is a ceiling that REFUSES rather than evicts, which is right —
    /// nothing may delete a reader's capture to make room for another one. But
    /// with no removal at all the ceiling was a wall: once
    /// ``ImportedCaptureLimits/maxCaptures`` were held, every further import
    /// failed with ``CaptureImportFailure/inboxFull`` and nothing on any screen
    /// could make room, so the retry the captures screen offered was
    /// guaranteed to fail on every tap, forever. This is the reader's own way
    /// to make room, and it is the only thing that deletes a capture.
    ///
    /// Refuses on an inbox this build cannot decode, for the same reason
    /// ``insert(contentsOf:)`` does: the rewrite would take captures it could
    /// not see with it.
    public func remove(id: String) -> ImportedCaptureRemovalOutcome {
        guard let existing = stored() else { return .inboxUnreadable }
        guard existing.contains(where: { $0.id == id }) else { return .notHeld }
        let next = existing.filter { $0.id != id }
        guard let payload = try? JSONEncoder().encode(next) else { return .notRemoved }
        store.setData(payload, forKey: Self.storeKey)
        // The store, not the write's return. A removal is claimed only where a
        // re-read no longer finds the capture.
        guard let after = stored() else { return .notRemoved }
        return after.contains(where: { $0.id == id }) ? .notRemoved : .removed
    }
}
