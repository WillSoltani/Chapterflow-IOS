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
    /// plus its analytics-consent decision — in EVERY suite those keys can live
    /// in. The presentation stores resolve the App Group suite and fall back to
    /// `.standard`; the consent store writes to `.standard`. Both are swept, and
    /// the store is reported erased only when a re-read finds nothing left.
    case accountDefaults
    /// The App Group snapshot the home-screen widgets read: the `shared.*`
    /// `UserDefaults` values ``SharedStateWriter`` publishes — streak, due
    /// reviews, daily goal and the book, chapter and progress of the
    /// continue-reading card, with its owner stamp and staged cover — and any
    /// legacy `AppGroupSnapshot.store` file an earlier build left. Unnamespaced,
    /// so the `account.<namespace>.` sweep never touched it.
    case appGroupWidgetSnapshot
    /// What an external surface staged for this account in the App Group: the
    /// Share/Action extension outbox — saved text, links and Ask queries — and
    /// the App-Intent artifacts (accumulated reading minutes, the Control
    /// Center audio command and its playing state, the pending control action).
    case appGroupExtensionStaging
    /// The one file tree in the App Group container an account can own outside
    /// the widget snapshot: this account's own subtree of the shared download
    /// directory, `Downloads/<storageNamespace>`, which
    /// ``FileStore/appGroup(storageNamespace:subdirectory:)`` roots at. Another
    /// account's subtree is that account's and is never removed (SHARED-DL).
    ///
    /// The app-level `ChapterFlow.store` sits in the same container and is NOT
    /// here. It is not an account's store — account rows live under
    /// `accounts/<storageNamespace>/ChapterFlow.private.store` — and it is not
    /// idle: the process opens it at bootstrap and holds that connection for
    /// its whole life. It is named in
    /// ``AccountErasureExclusion/appGroupSharedAppStore`` with the reason,
    /// because a purge that unlinked it destroyed the guest state this erasure
    /// promises to leave and pulled the database out from under a connection
    /// the sign-out on this same path writes through moments later.
    ///
    /// No shipping caller writes the shared download tree today —
    /// `FileStore.appGroup(storageNamespace:subdirectory:)` has none — so what this removes is
    /// an empty tree until one lands. `AppGroupSurfaceGuardTests` is what
    /// notices when one does.
    case appGroupSharedDownloads
    /// The book-cover `URLCache` (CL-176): `Caches/com.chapterflow.book-artwork`,
    /// up to 128 MB on disk, plus its in-memory decoded thumbnails.
    ///
    /// PROCESS-WIDE, not this account's alone: one cache serves every account
    /// and the signed-out browse, so erasing it takes every cover this device
    /// had fetched, not only the ones this account saw. Persistence cannot
    /// reach it (it is LibraryFeature's), so the erasure runs an eraser the
    /// composition root injects (`BookArtworkCache.eraseAll()`), and this store
    /// is reported erased only after that eraser returns.
    ///
    /// What "erased" means here: `URLCache.removeAllCachedResponses()`, run
    /// twice, so no cached response is kept. The cache's SQLite index files
    /// remain in the directory; they hold no response.
    case bookArtworkCache

    public static func < (lhs: AccountLocalStore, rhs: AccountLocalStore) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A local store an account erasure deliberately does not touch, with the reason.
public enum AccountErasureExclusion: String, Sendable, CaseIterable {
    /// Session tokens live in the Keychain and are cleared by sign-out, which
    /// runs after this erasure. Clearing them here would end the session before
    /// the erasure that needs it had finished.
    ///
    /// This covers the App Group Keychain (`group.com.chapterflow`) that the
    /// extensions are entitled to read as well: nothing of this account is put
    /// there — `KeychainEntitlementTests` pins the token store to the app's own
    /// access group — so there is nothing in it for an erasure to remove.
    case keychainSessionTokens
    /// Another account's private store. Each account's SwiftData store and
    /// download directory live under its own `storageNamespace`, so this
    /// erasure cannot reach one even by mistake.
    case otherAccountStores
    /// The app-level SwiftData store in the App Group, `ChapterFlow.store`.
    ///
    /// It is not this account's store. Account rows live under
    /// `accounts/<storageNamespace>/ChapterFlow.private.store`, opened from
    /// `AccountPersistenceResources`; what the shared store holds is the GUEST
    /// library cache — the catalog and the search index the signed-out browse
    /// writes through `LiveLibraryRepository` — which ``guestState`` says
    /// survives every account's deletion.
    ///
    /// It also cannot be removed as a file. `DefaultAppPersistenceLoader` opens
    /// it at bootstrap and the process holds that one connection for its whole
    /// life; the sign-out that follows a confirmed deletion writes through it
    /// (``UserDataWipe/wipeCacheRetainingUnsyncedWrites(userId:context:)``),
    /// and the signed-out entry surface browses through it again straight
    /// after. Unlinking a SQLite database — with its write-ahead log and
    /// shared-memory index — from under a live connection is the documented
    /// corruption path, and a `fileExists == false` re-read taken at that
    /// instant reports a file gone while saying nothing about the connection
    /// still holding it.
    ///
    /// The first half of that is a claim about the code, so a test keeps it
    /// true: `AppGroupSurfaceGuardTests` enumerates every product source that
    /// can reach this bundle, and a new consumer fails it until someone says
    /// which it is. An account-scoped writer landing here would make this
    /// exclusion false and would have to change the store's disposition, not
    /// this comment.
    case appGroupSharedAppStore
    /// Guest state, which belongs to no account and survives every account's
    /// deletion.
    ///
    /// Named here because it is REACHABLE, not because it is far away: the
    /// signed-out browse caches its catalog and search index through
    /// `LiveLibraryRepository` into the App Group's `ChapterFlow.store` — the
    /// same container as the widget snapshot this erasure does remove. The
    /// purge removes container items by name and that name is not among them;
    /// see ``appGroupSharedAppStore``, which is the promise this exclusion
    /// depends on.
    case guestState
    /// Device-level settings that describe the device rather than the account,
    /// including the App Group's `focusFilter.isReadingFocusActive` — the state
    /// of a system Focus this device is in. `ReadingFocusFilterIntent` names the
    /// key and `AppModel` only reads it; no shipped code writes it today.
    case deviceLevelSettings
    /// The widget timelines WidgetKit has already rendered. The App Group
    /// content behind them IS erased (``AccountLocalStore/appGroupWidgetSnapshot``)
    /// and the erasure asks the system to re-render through
    /// ``WidgetSurfaceRefreshing``, but the drawn timeline itself belongs to
    /// WidgetKit: the reload is a request the system schedules, not a deletion
    /// this app performs. What a re-render reads is empty, and the widget's own
    /// fail-closed state is what it then shows.
    case renderedWidgetTimelines
    /// The app's Core Spotlight index: the catalog and chapters a session
    /// indexed for system search (CL-161).
    ///
    /// Not removed by this erasure, because this package cannot reach it: the
    /// indexer is a LibraryFeature actor above Persistence. It is removed by
    /// AppFeature instead, on every path out of a session (each of
    /// `SessionCoordinator`'s teardowns removes it through its
    /// `removeSpotlightIndex` seam, whose production value is
    /// `spotlightIndexer.removeAll()`) and whenever a launch finds an owed purge debt
    /// (`SessionCoordinator.removeSpotlightIndexForLaunchPurge()`). Named here so the
    /// enumeration's claim to be exhaustive is true.
    case spotlightIndex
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
    /// Staged captures the erasure kept that might have been this account's:
    /// rows staged as unattributed and elements no build could decode
    /// (``AppGroupPurgeOutcome/unattributedCaptureResidue``). `nil` is unknown,
    /// never zero (CAPTURE-RESIDUE, CL-029).
    ///
    /// Defaults to `0` for a receipt built by something that stages nothing
    /// (a test double, a store-only erasure). ``LiveAccountErasure`` always
    /// passes what it measured, and a flow with no erasure wired passes `nil`.
    public let unattributedCaptureResidue: Int?

    public init(
        erased: [AccountLocalStore],
        failed: [AccountLocalStore],
        excluded: [AccountErasureExclusion] = AccountErasureExclusion.allCases,
        unattributedCaptureResidue: Int? = 0
    ) {
        self.erased = erased
        self.failed = failed
        self.excluded = excluded
        self.unattributedCaptureResidue = unattributedCaptureResidue
    }

    /// True when every account-owned store was measured removed. This, and
    /// nothing about residue, is what settles an owed purge debt: the residue is
    /// kept by policy, so folding it in would keep a debt owed on every launch
    /// for rows the purge will never take.
    public var ownedStoresErased: Bool {
        failed.isEmpty && Set(erased) == Set(AccountLocalStore.allCases)
    }

    /// True only when every account-owned store was removed AND a re-read found
    /// no staged capture left that might have been this account's. A receipt
    /// with residue, or with an unread residue, never says the device is clear.
    public var isComplete: Bool {
        ownedStoresErased && unattributedCaptureResidue == 0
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
    private let defaultsSuites: [UserDefaults]
    private let appGroup: AppGroupAccountPurge
    private let eraseBookArtworkCache: @Sendable () async -> Void

    /// Every `UserDefaults` suite this account's keys can actually be in.
    ///
    /// `KeyValueStore`, `AppPreferences` and `DailyGoalStore` each resolve
    /// `UserDefaults(suiteName: AppGroup.identifier)` and fall back to
    /// `.standard` when the group is unavailable, while the analytics-consent
    /// store writes to `.standard` outright. Sweeping one suite and not the
    /// other left the account's reading tone, theme, font scale, audio speed,
    /// daily goal and key-value rows on the device.
    public static func productionDefaultsSuites() -> [UserDefaults] {
        AccountDefaultsPurge.productionSuites()
    }

    /// - Parameter appGroup: the purge for the stores the account's namespace
    ///   does not address — the widget snapshot and the extension staging in
    ///   the shared App Group. Deliberately has no default: a caller that got
    ///   one for free would not notice it was erasing the real device's App
    ///   Group, and a test that got one for free would not notice it was
    ///   erasing nothing.
    /// - Parameter eraseBookArtworkCache: erases the process's book-cover
    ///   cache (``AccountLocalStore/bookArtworkCache``). Persistence cannot
    ///   import the LibraryFeature cache, so the composition root passes
    ///   `BookArtworkCache.eraseAll()`; an AppFeature source scan pins that
    ///   production site. The default erases nothing and is for constructions
    ///   with no cover cache of their own (tests, previews).
    public init(
        resources: AccountPersistenceResources,
        downloads: (any DownloadInfoProviding)?,
        appGroup: AppGroupAccountPurge,
        defaultsSuites: [UserDefaults] = LiveAccountErasure.productionDefaultsSuites(),
        eraseBookArtworkCache: @escaping @Sendable () async -> Void = {}
    ) {
        self.resources = resources
        self.downloads = downloads
        self.appGroup = appGroup
        self.defaultsSuites = defaultsSuites
        self.eraseBookArtworkCache = eraseBookArtworkCache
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
            if await eraseDownloads(downloads, accountID: accountID) {
                erased.append(.downloads)
            } else {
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

        // Measured, not assumed: the sweep re-reads and only then says which
        // list `.accountDefaults` belongs on.
        if purgeAccountDefaults() {
            erased.append(.accountDefaults)
        } else {
            failed.append(.accountDefaults)
        }

        // The cover cache, process-wide (CL-176). Reported only once the
        // injected eraser has returned: the claim follows the work.
        await eraseBookArtworkCache()
        erased.append(.bookArtworkCache)

        // Last, because it ends by asking WidgetKit to re-render: the widgets
        // must read the device this erasure finished with, not the one it was
        // halfway through. Measured the same way — key by key and file by file,
        // then re-read.
        // The fingerprint, not the subject: the staged capture rows carry the
        // one-way digest, and it is what lets this account's captures be taken
        // without taking another signed-in account's, or the ones no account
        // could be named for.
        let appGroupOutcome = await appGroup.purge(
            accountFingerprint: AccountFingerprint.of(accountSubject: accountID),
            storageNamespace: resources.storageNamespace
        )
        erased.append(contentsOf: appGroupOutcome.erased)
        failed.append(contentsOf: appGroupOutcome.failed)

        return AccountErasureReceipt(
            erased: erased.sorted(),
            failed: failed.sorted(),
            unattributedCaptureResidue: appGroupOutcome.unattributedCaptureResidue
        )
    }

    /// Removes this account's downloads and returns whether the device is
    /// measurably clear of them.
    ///
    /// A clean return from `deleteAllBookDownloads` is NOT evidence. The manager
    /// throws only when it is itself inactive and swallows every per-book
    /// outcome with `try?`, so a run in which each book's delete failed —
    /// because the session permit was quiesced, or the background store threw —
    /// returns exactly like a run that removed everything. Claiming `.downloads`
    /// on that return is how the entry surface came to say "its data removed
    /// from this device" over gigabytes of audio and chapter payloads that were
    /// still there. This is the largest store the erasure owns, so it gets the
    /// same treatment ``purgeAccountDefaults()`` gets: re-read, then claim.
    ///
    /// The re-read is ``DownloadInfoProviding/readStoredDownloads(userId:)``,
    /// the one inventory read that can say "unavailable" (V1-06). The legacy
    /// reads turn an unreadable inventory into `[]` and `0`, which is exactly
    /// what a cleared device reads as, so a manager that could not be asked was
    /// verified erased. ``DownloadInfoProviding/totalUsedBytes(userId:)`` still
    /// sums EVERY record and is asked too, but only after the measured read: a
    /// residue visible to either one is residue, and unknown is never clear.
    private func eraseDownloads(
        _ downloads: any DownloadInfoProviding,
        accountID: String
    ) async -> Bool {
        do {
            try await downloads.deleteAllBookDownloads(userId: accountID)
        } catch {
            // An inactive manager deleted nothing and cannot be asked what is
            // left either: its inventory answers empty for the same reason it
            // refused, and an unanswerable store is never a cleared one.
            return false
        }
        guard case .measured(let remaining) = await downloads.readStoredDownloads(userId: accountID) else {
            return false
        }
        let remainingBytes = await downloads.totalUsedBytes(userId: accountID)
        return remaining.isEmpty && remainingBytes == 0
    }

    /// Removes every `UserDefaults` key this account owns — the
    /// `account.<storageNamespace>.` presentation prefix used by
    /// `KeyValueStore`, `AppPreferences` and `DailyGoalStore`, and the
    /// account-namespaced analytics-consent decision — from every suite those
    /// stores can write to.
    ///
    /// Returns whether the device is actually clear of them: a re-read, not the
    /// fact that the loop ran. Anything the sweep could not remove (a key in a
    /// domain this suite does not own) is reported as an unerased store rather
    /// than counted as removed.
    private func purgeAccountDefaults() -> Bool {
        AccountDefaultsPurge.purge(
            namespace: resources.storageNamespace,
            suites: defaultsSuites
        )
    }
}

// MARK: - Defaults sweep

/// The `UserDefaults` half of an account erasure, in one place.
///
/// Shared by ``LiveAccountErasure`` — which runs while the account's session is
/// still assembled — and by ``AccountStoragePurge``, which finishes a purge owed
/// by a deletion that was interrupted, on a launch where no session exists at
/// all. Two copies of this sweep would be two chances for one of them to miss a
/// suite the account really writes to.
public enum AccountDefaultsPurge {

    /// Every `UserDefaults` suite an account's keys can actually be in.
    ///
    /// `KeyValueStore`, `AppPreferences` and `DailyGoalStore` each resolve
    /// `UserDefaults(suiteName: AppGroup.identifier)` and fall back to
    /// `.standard` when the group is unavailable, while the analytics-consent
    /// store writes to `.standard` outright. Sweeping one suite and not the
    /// other left the account's reading tone, theme, font scale, audio speed,
    /// daily goal and key-value rows on the device.
    public static func productionSuites() -> [UserDefaults] {
        var suites: [UserDefaults] = []
        if let group = UserDefaults(suiteName: AppGroup.identifier) {
            suites.append(group)
        }
        suites.append(.standard)
        return suites
    }

    /// Removes every key the namespace owns from every suite it can be in, and
    /// returns whether a RE-READ found the device clear of them — not whether
    /// the loop ran.
    public static func purge(namespace: String, suites: [UserDefaults]) -> Bool {
        for suite in suites {
            for key in accountKeys(namespace: namespace, in: suite) {
                suite.removeObject(forKey: key)
            }
        }
        return suites.allSatisfy { accountKeys(namespace: namespace, in: $0).isEmpty }
    }

    /// This account's keys visible through one suite. A suite's search list also
    /// covers the app's own domain, so a key may be seen through more than one
    /// suite; every suite is swept, so the re-read converges either way.
    static func accountKeys(namespace: String, in suite: UserDefaults) -> [String] {
        let presentationPrefix = "account.\(namespace)."
        let consentKey = AccountErasureRegistry.analyticsConsentKey(namespace: namespace)
        let pendingOptOutKey = AccountErasureRegistry.analyticsOptOutPendingKey(namespace: namespace)
        return suite.dictionaryRepresentation().keys.filter { key in
            key.hasPrefix(presentationPrefix) || key == consentKey || key == pendingOptOutKey
        }
    }
}

// MARK: - AccountWorkQuiescing

/// Stops the background work an account owns, and waits for it.
///
/// The seam exists for one ordering: a deletion confirmed by the server must
/// quiesce this account's writers BEFORE the local purge runs. A sync drain
/// already in flight would otherwise post mutations for an account the server
/// has deleted and write its acknowledgement rows back into a store the purge
/// has already swept and reported clear — and the sign-out that follows retains
/// exactly those rows.
///
/// Implementations must not return until the work they stopped has finished:
/// cancelling without joining leaves the same race with a smaller window.
@MainActor
public protocol AccountWorkQuiescing: Sendable {
    func quiesceAccountWork() async
}

/// Quiesces nothing. The default for call sites with no background work of
/// their own (previews, isolated tests).
@MainActor
public struct NoopAccountWorkQuiescing: AccountWorkQuiescing {
    public init() {}
    public func quiesceAccountWork() async {}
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

    /// Stores removed outside the SwiftData sweep. `.bookArtworkCache` is
    /// removed through the eraser the composition root injects.
    public static let externallyBacked: [AccountLocalStore] = [.downloads, .accountDefaults, .bookArtworkCache]

    /// Stores removed from the shared App Group by ``AppGroupAccountPurge``.
    ///
    /// Separate from ``externallyBacked`` because they are the one group whose
    /// contents are NOT addressed by the account's `storageNamespace`: the
    /// widgets and the extensions read them through the group identifier, so
    /// the namespace sweeps cannot reach them and a purge that ran only those
    /// sweeps left a deleted account's reading data on the home screen.
    public static let appGroupBacked: [AccountLocalStore] = [
        .appGroupWidgetSnapshot,
        .appGroupExtensionStaging,
        .appGroupSharedDownloads,
    ]

    /// The analytics-consent key `UserDefaultsAnalyticsConsentStore` writes.
    /// Spelled out here rather than imported because CoreKit sits above this
    /// package (Persistence depends only on Models). SettingsFeature's
    /// `AccountLifecycleWireContractTests` sees both and pins them together, so
    /// the two cannot drift apart silently.
    public static func analyticsConsentKey(namespace: String) -> String {
        "com.chapterflow.privacy.analyticsConsent.\(namespace)"
    }

    /// The pending analytics opt-out `UserDefaultsAnalyticsConsentStore` writes
    /// (V4-08): an opt-out the server has not confirmed yet. Spelled out for
    /// the same reason as ``analyticsConsentKey(namespace:)``; SettingsFeature's
    /// `AnalyticsConsentStateTests` pins the two spellings together.
    public static func analyticsOptOutPendingKey(namespace: String) -> String {
        "com.chapterflow.privacy.analyticsOptOutPending.\(namespace)"
    }
}
