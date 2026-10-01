import Foundation
import CryptoKit
import Persistence

/// One StoreKit transaction the server will never accept (or that the app never
/// posts, such as a family-shared one).
///
/// Keyed by a SHA-256 fingerprint of the ORIGINAL transaction id, so every
/// renewal of a rejected subscription maps to the same record and the raw id is
/// never written to disk (AGENTS.md §12).
public struct PermanentRejection: Codable, Sendable, Equatable {
    public let originalTransactionFingerprint: String
    public let productID: String
    public let reason: PermanentRejectionReason
    /// The server's error code, when the rejection came from the server.
    public let serverCode: String?
    public let recordedAt: Date

    public init(
        originalTransactionID: UInt64,
        productID: String,
        reason: PermanentRejectionReason,
        serverCode: String?,
        recordedAt: Date
    ) {
        self.originalTransactionFingerprint = Self.fingerprint(originalTransactionID)
        self.productID = productID
        self.reason = reason
        self.serverCode = serverCode
        self.recordedAt = recordedAt
    }

    static func fingerprint(_ originalTransactionID: UInt64) -> String {
        SHA256.hash(data: Data(String(originalTransactionID).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// The account's memory of permanently rejected Apple transactions (CL-051, CL-118).
///
/// The automatic StoreKit paths (the `Transaction.updates` listener,
/// `verifyCurrentEntitlements`, `EntitlementService.refresh`) consult it and never
/// re-post a remembered transaction; an explicit Restore or Purchase may retry
/// once. It persists in the account-scoped `KeyValueStore` that `SessionScope`
/// hands `EntitlementService` (`store:`), never in `UserDefaults.standard` or any
/// process-global store, so it survives relaunch for this account, is invisible
/// to a second account on the same device, and is purged with the account's
/// `account.<namespace>.` keys by `AccountErasure`.
///
/// A store created without a `KeyValueStore` remembers for the life of the
/// instance only; `StoreKitService` creates one on first use if `EntitlementService`
/// has not handed it the account store yet, which then absorbs anything recorded.
/// A corrupt persisted value reads back as empty: the next automatic pass posts
/// the transaction once more and re-records it (it never grants access).
@MainActor
public final class PermanentRejectionStore {

    /// Storage key; account scoping comes from the store's `keyPrefix`.
    public nonisolated static let storageKey = "com.chapterflow.billing.permanent-rejections.v1"

    private let store: KeyValueStore?
    private var recordsByFingerprint: [String: PermanentRejection]

    /// Creates the persistent memory over an account-scoped store.
    public init(store: KeyValueStore) {
        self.store = store
        let persisted = store.value([PermanentRejection].self, forKey: Self.storageKey) ?? []
        self.recordsByFingerprint = Dictionary(
            persisted.map { ($0.originalTransactionFingerprint, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Creates a memory that lives only as long as this instance.
    init() {
        self.store = nil
        self.recordsByFingerprint = [:]
    }

    /// Every remembered rejection, oldest first.
    public var rejections: [PermanentRejection] {
        recordsByFingerprint.values.sorted { lhs, rhs in
            lhs.recordedAt == rhs.recordedAt
                ? lhs.originalTransactionFingerprint < rhs.originalTransactionFingerprint
                : lhs.recordedAt < rhs.recordedAt
        }
    }

    /// The remembered rejection for a transaction's original id, if any.
    public func rejection(forOriginalTransactionID originalTransactionID: UInt64) -> PermanentRejection? {
        recordsByFingerprint[PermanentRejection.fingerprint(originalTransactionID)]
    }

    /// Records a rejection. A transaction already remembered keeps its first record.
    public func record(_ rejection: PermanentRejection) {
        guard recordsByFingerprint[rejection.originalTransactionFingerprint] == nil else { return }
        recordsByFingerprint[rejection.originalTransactionFingerprint] = rejection
        persist()
    }

    /// Forgets one transaction (the server later accepted it).
    public func clear(originalTransactionID: UInt64) {
        let key = PermanentRejection.fingerprint(originalTransactionID)
        guard recordsByFingerprint.removeValue(forKey: key) != nil else { return }
        persist()
    }

    /// Forgets every remembered rejection for this account.
    public func clearAll() {
        guard !recordsByFingerprint.isEmpty else { return }
        recordsByFingerprint.removeAll()
        persist()
    }

    /// Takes over every record of `other` this memory does not hold yet.
    func absorb(_ other: PermanentRejectionStore) {
        guard other !== self else { return }
        for rejection in other.rejections {
            record(rejection)
        }
    }

    private func persist() {
        guard let store else { return }
        if recordsByFingerprint.isEmpty {
            store.removeValue(forKey: Self.storageKey)
        } else {
            try? store.set(rejections, forKey: Self.storageKey)
        }
    }
}
