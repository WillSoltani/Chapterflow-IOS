import Foundation
import CryptoKit

// MARK: - Account fingerprint

/// The stable, one-way name a staged capture carries instead of an account id.
///
/// The App Group outbox is plain `UserDefaults` in a container the widgets and
/// both extensions can read, so the account's Cognito subject does not go in
/// it. A fingerprint is enough for the only question the importer asks — "is
/// this the account signed in now?" — and answering it needs no reversible
/// identifier on disk. Domain-separated so the digest cannot be replayed
/// against another use of the same subject.
public enum AccountFingerprint {

    /// The prefix mixed into every digest. Version it rather than reuse it: a
    /// change here makes old rows unrecognisable, which is a migration.
    public static let domain = "chapterflow.capture.account.v1:"

    /// The lowercase hex SHA-256 of `domain + subject`.
    ///
    /// - Parameter accountSubject: the account's stable server subject.
    public static func of(accountSubject: String) -> String {
        let digest = SHA256.hash(data: Data((domain + accountSubject).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Attribution

/// Why a staged capture names no account.
///
/// Each case is a different thing the extension found, and they are kept apart
/// because the reader is told a different thing in each: an unreadable session
/// is not the same as no session, and neither is a guess.
public enum UnattributedCaptureReason: String, Codable, Sendable, Equatable, CaseIterable {
    /// Nobody was signed in on this device when the capture was made.
    case noStoredSession
    /// A session exists but this process could not read or decode it. Unknown
    /// is not empty: the capture is held, not assigned.
    case sessionUnreadable
    /// A readable session that names no account subject to stamp.
    case sessionWithoutSubject
    /// Staged before captures carried attribution at all.
    case legacyUnstamped
}

/// Who a staged capture belongs to, decided at capture time.
///
/// `unattributed` is a positive statement, not a missing field: the extension
/// looked, could not name an account, and said so. An importer may hand such a
/// row to a reader to place, but it must never assign it to whoever signs in
/// next — the person who captured it and the person signing in are not
/// knowably the same.
public enum CaptureAttribution: Codable, Sendable, Equatable {
    case account(fingerprint: String)
    case unattributed(UnattributedCaptureReason)

    // The wire shape is written out by hand on both sides of the App Group —
    // here and in `SharedExtensionKit/ExtensionOutboxWriter.swift`. A
    // synthesised enum encoding would be a shape neither file states, and the
    // two are separate source trees that cannot share a type.
    private enum CodingKeys: String, CodingKey {
        case kind
        case accountFingerprint
        case reason
    }

    /// The `kind` discriminator values. Literals, because the extension mirror
    /// has to spell the same ones.
    public enum Wire {
        public static let account = "account"
        public static let unattributed = "unattributed"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case Wire.account:
            self = .account(
                fingerprint: try container.decode(String.self, forKey: .accountFingerprint)
            )
        case Wire.unattributed:
            self = .unattributed(
                try container.decode(UnattributedCaptureReason.self, forKey: .reason)
            )
        default:
            // A kind this build does not know is not an account it may claim.
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "unknown capture attribution kind"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .account(let fingerprint):
            try container.encode(Wire.account, forKey: .kind)
            try container.encode(fingerprint, forKey: .accountFingerprint)
        case .unattributed(let reason):
            try container.encode(Wire.unattributed, forKey: .kind)
            try container.encode(reason, forKey: .reason)
        }
    }
}

// MARK: - Schema

/// The staged-row schema the extensions write and the app reads.
public enum ExtensionCaptureSchema {
    /// Rows written before attribution existed carry no version at all; they
    /// decode as version 1 and as ``UnattributedCaptureReason/legacyUnstamped``.
    public static let legacyVersion = 1
    /// Rows carrying `schemaVersion` and `attribution`.
    public static let currentVersion = 2
}

// MARK: - Limits

/// What one extension launch is allowed to stage.
///
/// An extension gets a small memory allowance and can be terminated without
/// notice. These ceilings keep a capture inside it, and — because a refusal is
/// returned rather than a truncation applied — keep the reader's content whole
/// or visibly refused, never silently shortened.
public enum ExtensionCaptureLimits {
    /// The encoded ceiling for a single staged row.
    public static let maxRowBytes = 64 * 1024
    /// How many captures may wait for the app to drain them.
    public static let maxStagedRows = 200
}

// MARK: - Outcome

/// Why a capture was not staged.
public enum ExtensionCaptureFailure: String, Sendable, Equatable, CaseIterable {
    /// This process cannot address the App Group at all. Unanswerable is not
    /// empty and it is certainly not saved.
    case sharedStorageUnavailable
    /// The capture exceeds ``ExtensionCaptureLimits/maxRowBytes``.
    case captureTooLarge
    /// ``ExtensionCaptureLimits/maxStagedRows`` are already waiting.
    case outboxFull
    /// The row could not be encoded.
    case encodingFailed
    /// The store accepted the write and a re-read did not find it. The only
    /// honest reading of that is that the capture is not kept.
    case notReadableBack
}

/// What a commit did.
public enum ExtensionCaptureCommit: Sendable, Equatable {
    /// The row is in the outbox and a re-read found it there.
    case committed
    /// This exact capture was already staged. A second tap is the same unit of
    /// work, not a second one.
    case alreadyCommitted
    /// Nothing was staged, for this reason. The caller must say so.
    case notCommitted(ExtensionCaptureFailure)
}

// MARK: - Storage seam

/// The bytes behind the outbox key.
///
/// A seam rather than a direct `UserDefaults` call so a commit can be proved to
/// report a store that drops the write, instead of assuming one never does.
public protocol ExtensionOutboxStorage: Sendable {
    /// Whether this process can address the backing store at all. A store it
    /// cannot open is unanswerable, which is not the same as empty.
    var isAvailable: Bool { get }
    /// The currently stored payload, read fresh.
    func readOutboxData() -> Data?
    /// Stores `data` and asks the backing store to persist it. Returns whether
    /// the store reported the write as persisted.
    func writeOutboxData(_ data: Data) -> Bool
    /// Removes the payload.
    func removeOutboxData()
}

/// The production storage: the App Group `UserDefaults` suite the extensions
/// write and ``AppGroupAccountPurge`` erases under
/// ``AccountLocalStore/appGroupExtensionStaging``.
///
/// Every access opens the suite again rather than holding one instance, so the
/// re-read that confirms a commit is a fresh read of the persisted database and
/// not the same in-memory cache that just accepted the write.
public struct AppGroupOutboxStorage: ExtensionOutboxStorage {
    private let suiteName: String
    private let key: String

    public init(suiteName: String = AppGroup.identifier, key: String = ExtensionOutbox.outboxKey) {
        self.suiteName = suiteName
        self.key = key
    }

    private func suite() -> UserDefaults? { UserDefaults(suiteName: suiteName) }

    public var isAvailable: Bool { suite() != nil }

    public func readOutboxData() -> Data? { suite()?.data(forKey: key) }

    public func writeOutboxData(_ data: Data) -> Bool {
        guard let defaults = suite() else { return false }
        defaults.set(data, forKey: key)
        // An extension process can be terminated the moment its UI dismisses.
        // `synchronize()` is the one signal available that the defaults
        // database was written out rather than left in this process's cache.
        return defaults.synchronize()
    }

    public func removeOutboxData() {
        guard let defaults = suite() else { return }
        defaults.removeObject(forKey: key)
        _ = defaults.synchronize()
    }
}
