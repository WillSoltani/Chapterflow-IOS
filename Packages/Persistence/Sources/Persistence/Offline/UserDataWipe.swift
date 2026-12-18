import Foundation
import SwiftData

// MARK: - UnsyncedRetentionWarning

/// A typed warning surfaced when signing out leaves unsynced, account-bound
/// writes retained on device (D2-UNSYNCED-SIGNOUT =
/// RETAIN_ENCRYPTED_ACCOUNT_BOUND_AND_WARN).
///
/// The retained ``PendingMutation`` rows stay account-scoped (`userId`) in the
/// data-protected SwiftData store and replay only after the same account signs
/// back in — a different account never observes or replays them. UI copy for this
/// warning is owned by the presentation layer (DESIGN_LANGUAGE_SPEC voice); this
/// value is the model-level signal it renders.
public struct UnsyncedRetentionWarning: Sendable, Equatable {
    /// The account (Cognito subject) whose unsynced writes were retained.
    public let accountID: String
    /// How many account-bound writes were retained across sign-out.
    public let retainedWriteCount: Int

    public init(accountID: String, retainedWriteCount: Int) {
        self.accountID = accountID
        self.retainedWriteCount = retainedWriteCount
    }
}

// MARK: - UserDataWipe

/// Deletes cached rows owned by a given user, leaving other users' rows intact
/// (relevant when the device is shared or has multiple accounts).
public enum UserDataWipe {
    /// Deletes every offline-schema row for `userId` from `context` and saves,
    /// including unsynced ``PendingMutation`` writes.
    ///
    /// This is the **consented account-erasure** primitive (delete-account /
    /// explicit reset), NOT the sign-out path. Sign-out must retain unsynced writes
    /// via ``wipeCacheRetainingUnsyncedWrites(userId:context:)``.
    ///
    /// This is a synchronous main-actor operation. For background wipes,
    /// use ``BackgroundStore.wipeUserData(userId:)``.
    @MainActor
    public static func wipe(userId: String, context: ModelContext) throws {
        let uid = userId
        try context.delete(model: CachedBook.self,
                           where: #Predicate<CachedBook> { $0.userId == uid })
        try context.delete(model: CachedChapter.self,
                           where: #Predicate<CachedChapter> { $0.userId == uid })
        try context.delete(model: CachedManifest.self,
                           where: #Predicate<CachedManifest> { $0.userId == uid })
        try context.delete(model: CachedProgress.self,
                           where: #Predicate<CachedProgress> { $0.userId == uid })
        try context.delete(model: CachedBookState.self,
                           where: #Predicate<CachedBookState> { $0.userId == uid })
        try context.delete(model: CachedQuizState.self,
                           where: #Predicate<CachedQuizState> { $0.userId == uid })
        try context.delete(model: CachedNotebookEntry.self,
                           where: #Predicate<CachedNotebookEntry> { $0.userId == uid })
        try context.delete(model: CachedHighlight.self,
                           where: #Predicate<CachedHighlight> { $0.userId == uid })
        try context.delete(model: CachedReviewCard.self,
                           where: #Predicate<CachedReviewCard> { $0.userId == uid })
        try context.delete(model: PendingMutation.self,
                           where: #Predicate<PendingMutation> { $0.userId == uid })
        try context.delete(model: CachedBookDownload.self,
                           where: #Predicate<CachedBookDownload> { $0.userId == uid })
        try context.delete(model: CachedDownloadedSegment.self,
                           where: #Predicate<CachedDownloadedSegment> { $0.userId == uid })
        // What the server said about this account's work. Erasure removes the
        // record with the work; sign-out deliberately keeps it (see below).
        let outcomePrefix = MutationOutcomeLedger.accountPrefix(userId: uid)
        try context.delete(model: CachedKeyValue.self,
                           where: #Predicate<CachedKeyValue> { $0.key.starts(with: outcomePrefix) })
        // Everything else this account owns in the key-value cache — cached
        // authoritative lists and pointers to its own work. Account-keyed rather
        // than account-columned, so an erasure that skipped this prefix would
        // leave one account's data behind for the device's next user.
        let accountPrefix = AccountScopedCache.prefix(userId: uid)
        try context.delete(model: CachedKeyValue.self,
                           where: #Predicate<CachedKeyValue> { $0.key.starts(with: accountPrefix) })
        try context.save()
    }

    /// Sign-out wipe that RETAINS unsynced account-bound writes.
    ///
    /// Deletes only the rebuildable, server-authoritative cache for `userId`
    /// (re-fetched on next sign-in) and deliberately leaves that user's
    /// ``PendingMutation`` outbox in place, account-scoped and data-protected, so
    /// no unsynced write is silently lost at sign-out
    /// (RETAIN_ENCRYPTED_ACCOUNT_BOUND_AND_WARN). Rows owned by other accounts are
    /// untouched.
    ///
    /// - Returns: a typed ``UnsyncedRetentionWarning`` when one or more writes were
    ///   retained, or `nil` when the account had nothing unsynced.
    @MainActor
    @discardableResult
    public static func wipeCacheRetainingUnsyncedWrites(
        userId: String,
        context: ModelContext
    ) throws -> UnsyncedRetentionWarning? {
        let uid = userId
        try context.delete(model: CachedBook.self,
                           where: #Predicate<CachedBook> { $0.userId == uid })
        try context.delete(model: CachedChapter.self,
                           where: #Predicate<CachedChapter> { $0.userId == uid })
        try context.delete(model: CachedManifest.self,
                           where: #Predicate<CachedManifest> { $0.userId == uid })
        try context.delete(model: CachedProgress.self,
                           where: #Predicate<CachedProgress> { $0.userId == uid })
        try context.delete(model: CachedBookState.self,
                           where: #Predicate<CachedBookState> { $0.userId == uid })
        try context.delete(model: CachedQuizState.self,
                           where: #Predicate<CachedQuizState> { $0.userId == uid })
        try context.delete(model: CachedNotebookEntry.self,
                           where: #Predicate<CachedNotebookEntry> { $0.userId == uid })
        try context.delete(model: CachedHighlight.self,
                           where: #Predicate<CachedHighlight> { $0.userId == uid })
        try context.delete(model: CachedReviewCard.self,
                           where: #Predicate<CachedReviewCard> { $0.userId == uid })
        try context.delete(model: CachedBookDownload.self,
                           where: #Predicate<CachedBookDownload> { $0.userId == uid })
        try context.delete(model: CachedDownloadedSegment.self,
                           where: #Predicate<CachedDownloadedSegment> { $0.userId == uid })
        // PendingMutation is intentionally NOT deleted — unsynced writes are retained.
        // Neither are this account's mutation-outcome records: each one stands in
        // for a journal row the server already acknowledged, so dropping it at
        // sign-out would let the same work be offered — and applied — again when
        // the account signs back in.
        // The account-scoped key-value cache is retained for the same reason and
        // one more: it holds the cached block list, which is the only thing
        // keeping a blocked person hidden once their block has been applied and
        // its row deleted. Signing out must not un-hide anybody.
        try context.save()

        let retained = try context.fetchCount(
            FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.userId == uid })
        )
        return retained > 0
            ? UnsyncedRetentionWarning(accountID: userId, retainedWriteCount: retained)
            : nil
    }
}

// MARK: - BackgroundStore extension

extension BackgroundStore {
    /// Deletes all offline-schema rows for `userId` on the background actor.
    public func wipeUserData(userId: String) throws {
        let uid = userId
        try modelContext.delete(model: CachedBook.self,
                                where: #Predicate<CachedBook> { $0.userId == uid })
        try modelContext.delete(model: CachedChapter.self,
                                where: #Predicate<CachedChapter> { $0.userId == uid })
        try modelContext.delete(model: CachedManifest.self,
                                where: #Predicate<CachedManifest> { $0.userId == uid })
        try modelContext.delete(model: CachedProgress.self,
                                where: #Predicate<CachedProgress> { $0.userId == uid })
        try modelContext.delete(model: CachedBookState.self,
                                where: #Predicate<CachedBookState> { $0.userId == uid })
        try modelContext.delete(model: CachedQuizState.self,
                                where: #Predicate<CachedQuizState> { $0.userId == uid })
        try modelContext.delete(model: CachedNotebookEntry.self,
                                where: #Predicate<CachedNotebookEntry> { $0.userId == uid })
        try modelContext.delete(model: CachedHighlight.self,
                                where: #Predicate<CachedHighlight> { $0.userId == uid })
        try modelContext.delete(model: CachedReviewCard.self,
                                where: #Predicate<CachedReviewCard> { $0.userId == uid })
        try modelContext.delete(model: PendingMutation.self,
                                where: #Predicate<PendingMutation> { $0.userId == uid })
        try modelContext.delete(model: CachedBookDownload.self,
                                where: #Predicate<CachedBookDownload> { $0.userId == uid })
        try modelContext.delete(model: CachedDownloadedSegment.self,
                                where: #Predicate<CachedDownloadedSegment> { $0.userId == uid })
        let outcomePrefix = MutationOutcomeLedger.accountPrefix(userId: uid)
        try modelContext.delete(
            model: CachedKeyValue.self,
            where: #Predicate<CachedKeyValue> { $0.key.starts(with: outcomePrefix) }
        )
        let accountPrefix = AccountScopedCache.prefix(userId: uid)
        try modelContext.delete(
            model: CachedKeyValue.self,
            where: #Predicate<CachedKeyValue> { $0.key.starts(with: accountPrefix) }
        )
        try modelContext.save()
    }
}

// MARK: - Account-private store erasure

extension UserDataWipe {
    /// Every model this erasure deletes, named. ``AccountErasureTests`` compares
    /// this against ``PersistenceSchemaV8/models``, so a model added to the
    /// shipping schema and not to this sweep fails the build rather than
    /// silently surviving an account deletion.
    public static let accountPrivateStoreModelNames: [String] = [
        "CachedKeyValue", "LocalAnnotation", "PendingAnnotationUpload",
        "PendingReviewGrade", "PendingCommitmentUpload", "PendingScenarioUpload",
        "CachedBook", "CachedChapter", "CachedManifest",
        "CachedProgress", "CachedBookState", "CachedQuizState",
        "CachedNotebookEntry", "CachedHighlight", "CachedReviewCard",
        "PendingMutation",
        "CachedBookDownload", "CachedDownloadedSegment",
        "CachedAskThread",
    ]

    /// Erases EVERY row in one account's private SwiftData store.
    ///
    /// This is the account-deletion sweep, and it is deliberately not
    /// `userId`-filtered. ``wipe(userId:context:)`` can only reach rows that
    /// carry an account column or an account-scoped key, and much of what an
    /// account owns carries neither: ``LocalAnnotation`` and the legacy upload
    /// queues have no `userId` at all, and live writers key ``CachedKeyValue``
    /// rows as `notebook.pendingMutations.<accountId>`,
    /// `notebook.entries.<accountId>`, engagement/journey/library caches and
    /// SyncStore create-receipts — none of which sit under the two prefixes that
    /// wipe deletes. A `userId` filter therefore leaves the reader's notes, the
    /// notebook's own outbox and the Q&A threads behind after a deletion that
    /// told the user everything was gone.
    ///
    /// Taking ``AccountPersistenceResources`` is what makes the unfiltered sweep
    /// sound: that bundle can only be produced by the account-persistence
    /// loader, which opens one store per `storageNamespace`. There is no second
    /// account's row in this store to delete, and another account's store is
    /// unreachable from here.
    ///
    /// - Note: sign-out must NOT call this — it retains unsynced writes via
    ///   ``wipeCacheRetainingUnsyncedWrites(userId:context:)``.
    @MainActor
    public static func eraseAccountPrivateStore(
        userId: String,
        resources: AccountPersistenceResources
    ) throws {
        let context = resources.controller.mainContext
        // The account-columned sweep first, so a store that somehow holds a
        // second account's rows still loses this account's rows by column even
        // if a later delete fails.
        try wipe(userId: userId, context: context)

        try context.delete(model: CachedKeyValue.self)
        try context.delete(model: LocalAnnotation.self)
        try context.delete(model: PendingAnnotationUpload.self)
        try context.delete(model: PendingReviewGrade.self)
        try context.delete(model: PendingCommitmentUpload.self)
        try context.delete(model: PendingScenarioUpload.self)
        try context.delete(model: CachedBook.self)
        try context.delete(model: CachedChapter.self)
        try context.delete(model: CachedManifest.self)
        try context.delete(model: CachedProgress.self)
        try context.delete(model: CachedBookState.self)
        try context.delete(model: CachedQuizState.self)
        try context.delete(model: CachedNotebookEntry.self)
        try context.delete(model: CachedHighlight.self)
        try context.delete(model: CachedReviewCard.self)
        try context.delete(model: PendingMutation.self)
        try context.delete(model: CachedBookDownload.self)
        try context.delete(model: CachedDownloadedSegment.self)
        try context.delete(model: CachedAskThread.self)
        try context.save()
    }
}
