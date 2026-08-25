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

    // MARK: - Writing

    /// Stores `capture` and reports whether a re-read found it there.
    ///
    /// The re-read is the point. The caller's next act is to delete the staged
    /// row this capture came from, and it may only do that on evidence that the
    /// account's store holds the capture — not on the strength of a `set` that
    /// returned.
    public func insert(_ capture: ImportedCapture) -> CaptureImportOutcome {
        guard let existing = stored() else { return .failed(.inboxUnreadable) }
        if existing.contains(where: { $0.id == capture.id }) {
            // Already held. Deliberately NOT overwritten: the stored copy is
            // the one whose durability was confirmed, and re-writing it would
            // put a second unconfirmed write between the reader and their work.
            return .alreadyImported
        }
        guard existing.count < ImportedCaptureLimits.maxCaptures else {
            return .failed(.inboxFull)
        }

        let next = existing + [capture]
        guard let payload = try? JSONEncoder().encode(next) else {
            return .failed(.encodingFailed)
        }
        guard payload.count <= ImportedCaptureLimits.maxInboxBytes else {
            return .failed(.inboxTooLarge)
        }
        guard (try? store.set(next, forKey: Self.storeKey)) != nil else {
            return .failed(.encodingFailed)
        }
        guard contains(id: capture.id) else { return .failed(.notReadableBack) }
        return .imported
    }
}
