import Foundation
import SwiftData

// MARK: - AccountLocalStore

/// Every durable local store a signed-in account owns, named once so an erasure
/// can report exactly what it removed instead of claiming a clean device.
///
/// The list is the enumeration, not a sample: a new account-owned store must be
/// added here, and ``AccountErasureRegistry/allAccountOwned`` fails the build's
/// exhaustiveness test if the erasure stops covering one of them.
public enum AccountLocalStore: String, Sendable, CaseIterable, Comparable {
    /// Downloaded audio segments and chapter payloads on disk, plus the
    /// `CachedBookDownload` / `CachedDownloadedSegment` rows that address them.
    case downloads
    /// `Cached*` rows: the server-authoritative content cache for this account.
    case offlineContentCache
    /// `PendingMutation` rows — writes this account made that the server has
    /// not accepted yet.
    case pendingMutationOutbox
    /// `MutationOutcomeLedger` records: what the server said about this
    /// account's work.
    case mutationOutcomeLedger
    /// `AccountScopedCache` key-value rows, including the SafetyJournal roster
    /// and the cached block list.
    case accountScopedCache
    /// `CachedAskThread` rows — the "Ask the book" Q&A the reader wrote.
    case askThreads
    /// `LocalAnnotation` and its upload queue — highlights, notes, bookmarks.
    case readerAnnotations
    /// The pre-outbox upload queues still in the shipping schema
    /// (`PendingReviewGrade`, `PendingCommitmentUpload`, `PendingScenarioUpload`).
    case legacyUploadQueues
    /// `UserDefaults` under this account's `account.<storageNamespace>.` prefix,
    /// plus its analytics-consent decision.
    case accountDefaults

    public static func < (lhs: AccountLocalStore, rhs: AccountLocalStore) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A local store an account erasure deliberately does not touch, with the reason.
public enum AccountErasureExclusion: String, Sendable, CaseIterable {
    /// Session tokens live in the Keychain and are cleared by sign-out, which
    /// runs after this erasure. Clearing them here would end the session before
    /// the erasure that needs it had finished.
    case keychainSessionTokens
    /// Another account's private store. Each account's SwiftData store and
    /// download directory live under its own `storageNamespace`, so this
    /// erasure cannot reach one even by mistake.
    case otherAccountStores
    /// Guest state, which belongs to no account and survives every account's
    /// deletion.
    case guestState
    /// Device-level settings that describe the device rather than the account.
    case deviceLevelSettings
}

// MARK: - Receipt

/// What an erasure actually did, store by store.
///
/// `failed` being non-empty means the purge was PARTIAL: the caller must say so
/// rather than report a device with nothing left on it.
public struct AccountErasureReceipt: Sendable, Equatable {
    public let erased: [AccountLocalStore]
    public let failed: [AccountLocalStore]
    public let excluded: [AccountErasureExclusion]

    public init(
        erased: [AccountLocalStore],
        failed: [AccountLocalStore],
        excluded: [AccountErasureExclusion] = AccountErasureExclusion.allCases
    ) {
        self.erased = erased
        self.failed = failed
        self.excluded = excluded
    }

    /// True only when every account-owned store was removed.
    public var isComplete: Bool {
        failed.isEmpty && Set(erased) == Set(AccountLocalStore.allCases)
    }
}

// MARK: - AccountErasing

/// The local half of account deletion.
///
/// Deliberately separate from sign-out: sign-out RETAINS this account's unsynced
/// writes (``UserDataWipe/wipeCacheRetainingUnsyncedWrites(userId:context:)``),
/// while erasure removes the work along with the account. Nothing here decides
/// that an account was deleted — it runs only after the server has said so.
@MainActor
public protocol AccountErasing: Sendable {
    /// How many of this account's writes have not reached the server, or `nil`
    /// when the device cannot answer.
    ///
    /// `nil` is NOT zero: a caller must disclose "we could not check" rather
    /// than tell the user nothing is at stake.
    func unsyncedWriteCount(accountID: String) -> Int?

    /// Removes every local store this account owns and reports what it removed.
    ///
    /// Does not throw: a failure to erase one store is reported in the receipt
    /// so the caller can be honest about a partial purge instead of choosing
    /// between a false "all clear" and an unusable error.
    func eraseAccountData(accountID: String) async -> AccountErasureReceipt
}

// MARK: - LiveAccountErasure

/// Erases one account's local stores.
///
/// Constructed from ``AccountPersistenceResources``, which can only be produced
/// by the account-persistence loader. That is what makes the sweep of rows with
/// no account column (``LocalAnnotation`` and the legacy upload queues) sound:
/// the store this holds belongs to exactly one `storageNamespace`, so those rows
/// have no other owner.
@MainActor
public final class LiveAccountErasure: AccountErasing {
    private let resources: AccountPersistenceResources
    private let downloads: (any DownloadInfoProviding)?
    private let defaults: UserDefaults

    public init(
        resources: AccountPersistenceResources,
        downloads: (any DownloadInfoProviding)?,
        defaults: UserDefaults = .standard
    ) {
        self.resources = resources
        self.downloads = downloads
        self.defaults = defaults
    }

    public func unsyncedWriteCount(accountID: String) -> Int? {
        let uid = accountID
        return try? resources.controller.mainContext.fetchCount(
            FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.userId == uid })
        )
    }

    public func eraseAccountData(accountID: String) async -> AccountErasureReceipt {
        var erased: [AccountLocalStore] = []
        var failed: [AccountLocalStore] = []

        // Downloads first, and only first. The files on disk are addressed by
        // the `CachedBookDownload` rows the store wipe below deletes; erasing
        // the rows first would strand the bytes with nothing left to find them.
        if let downloads {
            do {
                try await downloads.deleteAllBookDownloads(userId: accountID)
                erased.append(.downloads)
            } catch {
                failed.append(.downloads)
            }
        } else {
            // No provider means this erasure cannot speak for the download
            // files. Reporting them erased would be a claim nothing measured.
            failed.append(.downloads)
        }

        do {
            try UserDataWipe.eraseAccountPrivateStore(
                userId: accountID,
                resources: resources
            )
            erased.append(contentsOf: AccountErasureRegistry.storeBacked)
        } catch {
            failed.append(contentsOf: AccountErasureRegistry.storeBacked)
        }

        purgeAccountDefaults()
        erased.append(.accountDefaults)

        return AccountErasureReceipt(erased: erased.sorted(), failed: failed.sorted())
    }

    /// Removes every `UserDefaults` key this account owns: the
    /// `account.<storageNamespace>.` presentation prefix used by
    /// `KeyValueStore`, `AppPreferences` and `DailyGoalStore`, and the
    /// account-namespaced analytics-consent decision.
    private func purgeAccountDefaults() {
        let namespace = resources.storageNamespace
        let presentationPrefix = "account.\(namespace)."
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(presentationPrefix) {
            defaults.removeObject(forKey: key)
        }
        defaults.removeObject(
            forKey: AccountErasureRegistry.analyticsConsentKey(namespace: namespace)
        )
    }
}

// MARK: - Registry

/// The mapping from account-owned stores to the mechanism that erases them.
public enum AccountErasureRegistry {
    /// Stores removed by the one SwiftData sweep
    /// (``UserDataWipe/eraseAccountPrivateStore(userId:resources:)``).
    public static let storeBacked: [AccountLocalStore] = [
        .offlineContentCache,
        .pendingMutationOutbox,
        .mutationOutcomeLedger,
        .accountScopedCache,
        .askThreads,
        .readerAnnotations,
        .legacyUploadQueues,
    ]

    /// Stores removed outside the SwiftData sweep.
    public static let externallyBacked: [AccountLocalStore] = [.downloads, .accountDefaults]

    /// The analytics-consent key `UserDefaultsAnalyticsConsentStore` writes.
    /// Spelled out here rather than imported because CoreKit sits above this
    /// package (Persistence depends only on Models). SettingsFeature's
    /// `AccountLifecycleWireContractTests` sees both and pins them together, so
    /// the two cannot drift apart silently.
    public static func analyticsConsentKey(namespace: String) -> String {
        "com.chapterflow.privacy.analyticsConsent.\(namespace)"
    }
}
