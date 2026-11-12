import Foundation
import SwiftData
import Testing
@testable import Persistence

/// WP-ACCOUNT-02 round 3 — the App Group half of a deletion the app called
/// complete.
///
/// The purge swept the account's `storageNamespace`: its private store, its
/// downloads, its `account.<namespace>.` defaults. None of that addresses the
/// App Group, and the App Group is where the account's reading data goes to be
/// READ BY THE HOME SCREEN — the streak, the due-review count, the daily goal
/// ring and the book, chapter and progress of the continue-reading card, plus
/// whatever the Share and Action extensions staged for import. So a deletion
/// the user confirmed, and that reported "its data removed from this device",
/// left that content in place with a widget still able to render it.
@Suite("App Group account erasure")
@MainActor
struct AppGroupAccountErasureTests {

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "cf-appgroup-erasure-\(UUID().uuidString)"
        )
    }

    /// The account's App Group content, written the way the app writes it.
    private func fillAppGroup(_ group: HermeticAppGroup) async throws {
        await group.writer.publishImmediately(SharedAppStateSnapshot(
            streakDays: 41,
            longestStreak: 60,
            streakShieldsHeld: 2,
            streakAtRisk: true,
            continueBookId: "deep-work",
            continueBookTitle: "Deep Work",
            continueBookCoverEmoji: "🧠",
            continueBookCoverColor: "#3A86FF",
            continueChapterNumber: 7,
            continueProgress: 0.42,
            dueReviewCount: 9,
            dailyGoalMinutes: 30,
            goalProgressMinutes: 12,
            lastUpdated: Date(timeIntervalSince1970: 1_800_000_000)
        ))
        group.outbox.write(PendingExtensionItem(
            kind: .link,
            text: "https://example.com/an-article-the-reader-saved",
            userNote: "read this next",
            sourceTitle: "Saved from Safari",
            attribution: .account(fingerprint: AccountFingerprint.of(accountSubject: "account-a"))
        ))
        for key in AppGroupAccountKeys.intentArtifacts {
            group.suite.set(11, forKey: key)
        }
        for name in AppGroupContainerPaths.storeFiles(
            AppGroupContainerPaths.widgetSnapshotStore
        ) {
            try Data("rows".utf8).write(to: group.url(name))
        }
        // SHARED-DL (CL-162): the account's files live in its own namespace's
        // subtree of the shared tree, where `FileStore.appGroup` now roots them.
        let downloads = group.url(AppGroupContainerPaths.sharedDownloadsSubtree(storageNamespace: "appgroup-erasure-a"))
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: downloads.appending(path: "chapter-7.m4a"))
    }

    // MARK: - The purge

    @Test("a confirmed deletion leaves the account nothing in the App Group")
    func deletionClearsEveryAppGroupSurface() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: "appgroup-erasure-a")
        // The app's own store in the same container, open the way production
        // keeps it open: one connection, held for the life of the process.
        let sharedStore = try group.openSharedAppStore()
        try group.seedGuestBrowseCache(in: sharedStore)
        try await fillAppGroup(group)

        // The content really is there before the purge, so what follows is a
        // measurement and not an empty App Group asserting about itself.
        #expect(group.reader.load().continueBookTitle == "Deep Work")
        #expect(group.outbox.readAll().count == 1)

        // What the widgets could still read at the moment the erasure asked the
        // system to re-render them.
        var atReload: SharedAppStateSnapshot?
        var stagedAtReload: Int?
        group.widgets.onReload = {
            atReload = group.reader.load()
            stagedAtReload = group.outbox.readAll().count
        }

        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: StubDownloadsForAppGroup(),
            appGroup: group.purge,
            defaultsSuites: [group.suite]
        )
        let receipt = await erasure.eraseAccountData(accountID: "account-a")

        #expect(receipt.isComplete)
        #expect(Set(receipt.erased).isSuperset(of: Set(AccountErasureRegistry.appGroupBacked)))
        #expect(receipt.failed.isEmpty)

        // The widget snapshot.
        let after = group.reader.load()
        #expect(after.continueBookId == nil)
        #expect(after.continueBookTitle == nil)
        #expect(after.continueChapterNumber == nil)
        #expect(after.continueProgress == nil)
        #expect(after.streakDays == 0)
        #expect(after.longestStreak == 0)
        #expect(after.dueReviewCount == 0)
        #expect(after.goalProgressMinutes == 0)
        #expect(after.dailyGoalMinutes == DailyGoalStore.defaultGoalMinutes)
        #expect(after.lastUpdated == .distantPast)
        for key in SharedStateKeys.all {
            #expect(group.suite.object(forKey: key) == nil)
        }

        // What the extensions and the external surfaces staged.
        #expect(group.outbox.readAll().isEmpty)
        for key in AppGroupAccountKeys.intentArtifacts {
            #expect(group.suite.object(forKey: key) == nil)
        }

        // The files.
        #expect(!group.exists(AppGroupContainerPaths.widgetSnapshotStore))
        #expect(!group.exists("\(AppGroupContainerPaths.widgetSnapshotStore)-wal"))
        #expect(!group.exists("\(AppGroupContainerPaths.widgetSnapshotStore)-shm"))
        #expect(!group.exists(AppGroupContainerPaths.sharedDownloadsSubtree(storageNamespace: "appgroup-erasure-a")))

        // And the one file in this container the purge must NOT remove: the
        // app's own store, which this process has open. Removing it took the
        // guest catalog `AccountErasureExclusion.guestState` promises to keep,
        // and unlinked a SQLite database — with its `-wal` and `-shm` — from
        // under a live connection the sign-out writes through moments later.
        #expect(group.exists(AppGroupContainerPaths.sharedMainStore))
        #expect(try group.guestBrowseRowCount(in: sharedStore) == 2)
        // And the receipt says so out loud rather than leaving it unmentioned.
        #expect(receipt.excluded.contains(.appGroupSharedAppStore))
        #expect(receipt.excluded.contains(.guestState))

        // The widget was told to re-render — once — and by then there was
        // nothing of this account left for it to render. A reload asked for
        // before the removals would have put the deleted account's book back on
        // the home screen for another timeline.
        #expect(group.widgets.reloadCount == 1)
        #expect(atReload?.continueBookId == nil)
        #expect(atReload?.streakDays == 0)
        #expect(stagedAtReload == 0)
    }

    // MARK: - Whose captures the erasure may take

    /// Deleting account A must not destroy account B's staged captures, or the
    /// ones no account could be named for.
    ///
    /// The purge deleted the whole `extension.outbox` key. Rows carry a
    /// ``CaptureAttribution``, so it was capable of narrowing and did not:
    /// erasing A silently took every row stamped for another account still
    /// signed in on the device and every unattributed row — captures the Share
    /// extension had already told the reader were kept, and that this app
    /// promises to add the next time it opens.
    @Test("erasing one account leaves the other account's staged captures alone")
    func purgeTakesOnlyTheErasedAccountsCaptures() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let otherAccount = AccountFingerprint.of(accountSubject: "account-b")
        let key = ExtensionOutbox.outboxKey
        group.suite.set(
            try JSONEncoder().encode([
                PendingExtensionItem(
                    id: "a1",
                    kind: .text,
                    text: "the erased account's passage",
                    attribution: .account(fingerprint: erasedAccountFingerprint)
                ),
                PendingExtensionItem(
                    id: "b1",
                    kind: .text,
                    text: "the other account's passage",
                    attribution: .account(fingerprint: otherAccount)
                ),
                PendingExtensionItem(
                    id: "orphan",
                    kind: .link,
                    text: "https://example.com/kept",
                    attribution: .unattributed(.noPublishedIdentity)
                ),
            ]),
            forKey: key
        )

        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint)

        #expect(outcome.isComplete)
        #expect(outcome.erased.contains(.appGroupExtensionStaging))
        let remaining = ExtensionOutbox.stagedCaptures(in: group.suite.data(forKey: key))
        #expect(remaining.rows.map(\.id) == ["b1", "orphan"])
        #expect(remaining.rows.map(\.text) == [
            "the other account's passage",
            "https://example.com/kept",
        ])
        // The keys that ARE this account's alone still go outright.
        #expect(group.suite.object(forKey: SharedCaptureIdentityStore.fingerprintKey) == nil)
    }

    @Test("erasing an account whose captures are the only ones staged clears the key")
    func purgeClearsTheOutboxWhenNothingElseIsStaged() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        group.suite.set(
            try JSONEncoder().encode([
                PendingExtensionItem(
                    id: "a1",
                    kind: .text,
                    text: "only this account's",
                    attribution: .account(fingerprint: erasedAccountFingerprint)
                ),
            ]),
            forKey: ExtensionOutbox.outboxKey
        )

        #expect(await group.purge.purge(accountFingerprint: erasedAccountFingerprint).isComplete)
        #expect(group.suite.object(forKey: ExtensionOutbox.outboxKey) == nil)
    }

    /// Bytes this build cannot walk are never rewritten, and never reported
    /// erased. The purge debt that named the store stays owed.
    @Test("a staged payload this build cannot read is refused, not overwritten")
    func purgeRefusesAnUnreadableStagedPayload() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        group.suite.set(Data("{".utf8), forKey: ExtensionOutbox.outboxKey)

        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint)

        #expect(outcome.failed.contains(.appGroupExtensionStaging))
        #expect(!outcome.isComplete)
        #expect(group.suite.data(forKey: ExtensionOutbox.outboxKey) == Data("{".utf8))
    }

    /// CL-101 deleted the App Group SwiftData snapshot store, and with it the
    /// writer's row deletion this suite used to drive. An install from a build
    /// that DID create one can still hold a book, chapter and progress in it,
    /// so the purge removes the store and its sidecars by their literal name.
    @Test("a legacy App Group snapshot store left by an earlier build is purged")
    func legacySnapshotStoreFilesArePurged() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        #expect(AppGroupContainerPaths.widgetSnapshotStore == "AppGroupSnapshot.store")
        let files = AppGroupContainerPaths.storeFiles(AppGroupContainerPaths.widgetSnapshotStore)
        #expect(files == ["AppGroupSnapshot.store", "AppGroupSnapshot.store-wal", "AppGroupSnapshot.store-shm"])
        for name in files { try Data("legacy rows".utf8).write(to: group.url(name)) }

        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint)

        #expect(outcome.erased.contains(.appGroupWidgetSnapshot))
        for name in files { #expect(!group.exists(name), "\(name) survived the purge") }
    }

    /// WP-ID-01B: the owner stamp names the account, so it goes with it — and
    /// the widgets are told to re-render only once it is gone.
    @Test("the purge removes the owner stamp before the widget reload")
    func purgeRemovesTheOwnerStamp() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let identity = SharedCaptureIdentityStore(suiteName: group.suiteName)
        #expect(identity.publish(accountSubject: erasedAccountSubject))
        let writer = SharedStateWriter(
            suiteName: group.suiteName, debounceInterval: 0, ownerBinding: .publishedCaptureIdentity
        )
        await writer.publishImmediately(SharedAppStateSnapshot(streakDays: 8, dueReviewCount: 2))
        #expect(group.suite.string(forKey: SharedStateKeys.ownerStamp) == erasedAccountFingerprint)
        #expect(group.reader.loadOwned()?.streakDays == 8)

        var stampAtReload: Any? = "not reloaded"
        group.widgets.onReload = { stampAtReload = group.suite.object(forKey: SharedStateKeys.ownerStamp) }
        let purge = AppGroupAccountPurge(
            sharedState: writer, staging: group.suite, containerRoot: group.containerRoot, widgets: group.widgets
        )
        let outcome = await purge.purge(accountFingerprint: erasedAccountFingerprint)

        #expect(outcome.erased.contains(.appGroupWidgetSnapshot))
        #expect(group.suite.object(forKey: SharedStateKeys.ownerStamp) == nil)
        #expect(stampAtReload == nil)
        #expect(group.widgets.reloadCount == 1)
        #expect(group.reader.ownership() == .unavailable(.noOwnerStamp))
    }

    /// What placeholder bytes could never have shown. The App Group holds the
    /// app's OWN store, `ChapterFlow.store`, and the app has it open:
    /// `DefaultAppPersistenceLoader` opens it at bootstrap and the process
    /// keeps that one connection. The deletion path writes through it straight
    /// after this purge — `signOutAfterAccountDeletion` runs the retention
    /// wiper against `persistence.controller.mainContext`, and the signed-out
    /// entry surface browses through it again — so a purge that removed the
    /// file with its write-ahead log and shared-memory index was unlinking a
    /// live database and reporting an erased store, while a `fileExists`
    /// re-read said nothing about the connection still holding it.
    @Test("the store the app holds open survives the purge, and stays usable")
    func theOpenSharedAppStoreSurvivesAndStaysUsable() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let sharedStore = try group.openSharedAppStore()
        try group.seedGuestBrowseCache(in: sharedStore)
        let context = sharedStore.mainContext
        // A previously signed-out identity's retained unsynced write: what the
        // sign-out policy deliberately keeps in this store. Not this account's,
        // and not this purge's to remove.
        context.insert(PendingMutation(
            userId: "someone-else",
            kindRaw: "progress",
            payloadJSON: "{}"
        ))
        try context.save()

        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint)
        #expect(outcome.isComplete)

        // Still on disk.
        #expect(group.exists(AppGroupContainerPaths.sharedMainStore))
        // Still readable through the connection that was open throughout —
        // including the guest catalog and search index the exclusion promises.
        #expect(try group.guestBrowseRowCount(in: sharedStore) == 2)
        #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 1)

        // Still writable: the retention wiper the deletion path runs next, then
        // the guest browse the signed-out entry surface makes right after.
        _ = try UserDataWipe.wipeCacheRetainingUnsyncedWrites(
            userId: "account-a",
            context: context
        )
        context.insert(CachedKeyValue(key: "library.catalog.v2", value: "{}"))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<CachedKeyValue>()) == 3)
        // And the other identity's retained write survived both.
        #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 1)
    }

    /// The window the sweep alone could not close. `EngagementRepository` hands
    /// a fresh snapshot to an unstructured `Task` as soon as a dashboard fetch
    /// succeeds, and `publish(_:)` holds it behind a half-second debounce — so a
    /// fetch that completed just before the user confirmed the deletion could
    /// republish the deleted account's streak and book into the App Group after
    /// the purge had reported it clear, and the widget would render it.
    @Test("a publish in flight cannot put the deleted account's book back")
    func aLatePublishCannotRepublishTheDeletedAccount() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let debounced = SharedStateWriter(suiteName: group.suiteName, debounceInterval: 60)
        let purge = AppGroupAccountPurge(
            sharedState: debounced,
            staging: group.suite,
            containerRoot: group.containerRoot,
            widgets: group.widgets
        )
        // The publish the dashboard fetch made, still pending.
        await debounced.publish(SharedAppStateSnapshot(
            streakDays: 41, continueBookId: "deep-work",
            continueBookTitle: "Deep Work", continueChapterNumber: 7
        ))

        #expect(await purge.purge(accountFingerprint: erasedAccountFingerprint).isComplete)

        // The pending flush is cancelled, and a publish that lands afterwards —
        // the Task that was already scheduled — writes nothing.
        await debounced.publishImmediately(SharedAppStateSnapshot(
            streakDays: 41, continueBookId: "deep-work",
            continueBookTitle: "Deep Work", continueChapterNumber: 7
        ))
        await debounced.updateGoalState(goalMinutes: 30, progressMinutes: 12)

        let after = group.reader.load()
        #expect(after.continueBookId == nil)
        #expect(after.continueBookTitle == nil)
        #expect(after.streakDays == 0)
        #expect(after.goalProgressMinutes == 0)

        // And the next account publishes normally: the seal belongs to the
        // deleted account, not to the app.
        await debounced.resumePublishing()
        await debounced.publishImmediately(SharedAppStateSnapshot(
            streakDays: 1, continueBookId: "next-account-book",
            continueBookTitle: "A New Book", continueChapterNumber: 1
        ))
        #expect(group.reader.load().continueBookId == "next-account-book")
    }

    /// The same rule the download store is held to: a store this process cannot
    /// ask about is never reported as a store it cleared.
    @Test("an App Group this process cannot address is reported unerased")
    func anUnreachableAppGroupIsNotReportedErased() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: "appgroup-erasure-unreachable")
        let unreachable = AppGroupAccountPurge(
            sharedState: SharedStateWriter(
                suiteName: "test.appgroup.unreachable.\(UUID().uuidString)",
                debounceInterval: 0
            ),
            staging: nil,
            containerRoot: nil,
            widgets: WidgetRefreshSpy()
        )

        let outcome = await unreachable.purge(accountFingerprint: erasedAccountFingerprint)
        #expect(!outcome.isComplete)
        #expect(Set(outcome.failed) == Set(AccountErasureRegistry.appGroupBacked))
        #expect(outcome.erased.isEmpty)

        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: StubDownloadsForAppGroup(),
            appGroup: unreachable,
            defaultsSuites: [try #require(
                UserDefaults(suiteName: "test.appgroup.unreachable.suite.\(UUID().uuidString)")
            )]
        ).eraseAccountData(accountID: "account-a")
        #expect(!receipt.isComplete)
        #expect(Set(receipt.failed) == Set(AccountErasureRegistry.appGroupBacked))
    }

    /// WP-COVER-02 — the removal the artwork actually rests on.
    ///
    /// A deleted account's cover is a picture of what it was reading, and it
    /// has TWO removers: ``SharedStateWriter/eraseSharedState()`` reclaims
    /// through the artwork slot it was configured with, and this purge removes
    /// the directory through the container root it was handed. The first one is
    /// not always there. A writer built without a slot — the default — answers
    /// `artworkStore.map { $0.reclaim() } ?? true`: cleared, without touching
    /// the container. `AppModel` attaches the slot before it settles an owed
    /// purge, but the erasure must not DEPEND on that ordering, on the
    /// attachment having completed, or on the purge being handed the process's
    /// configured publisher at all.
    ///
    /// So this drives the exact combination the ordering is protecting
    /// against: artwork staged, a publisher with no slot, a purge. Deleting the
    /// artwork removal from ``AppGroupAccountPurge/purge()`` fails here — and
    /// nowhere else, because every other test that stages artwork publishes
    /// through a configured writer.
    @Test("a purge whose publisher has no artwork slot still removes the artwork")
    func artworkIsRemovedEvenWhenThePublisherHasNoSlot() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        // The publisher as it exists before `configure(artworkStore:)` lands.
        let unconfigured = SharedStateWriter(suiteName: group.suiteName, debounceInterval: 0)
        let purge = AppGroupAccountPurge(
            sharedState: unconfigured,
            staging: group.suite,
            containerRoot: group.containerRoot,
            widgets: group.widgets
        )

        let identity = try #require(
            WidgetArtworkIdentity(bookId: "deep-work", fingerprint: "cover-v1")
        )
        let cover = Data(repeating: 0xAB, count: 4_096)
        #expect(group.artwork.stage(cover, for: identity))
        let file = group.url(AppGroupContainerPaths.widgetArtworkDirectory)
            .appending(path: WidgetArtworkStore.fileName)
        #expect((try? Data(contentsOf: file)) != nil)

        // The publisher's own erasure reports success — and leaves the imagery
        // exactly where it was. That is the window, stated as an assertion
        // rather than as a comment.
        #expect(await unconfigured.eraseSharedState())
        #expect(
            (try? Data(contentsOf: file)) != nil,
            "a writer with no artwork slot is not what clears the staged cover"
        )

        let outcome = await purge.purge(accountFingerprint: erasedAccountFingerprint)

        #expect(
            (try? Data(contentsOf: file)) == nil,
            "a deleted account's cover survived a purge whose publisher had no artwork slot"
        )
        #expect(group.artwork.artwork(for: identity) == nil)
        #expect(!group.exists(AppGroupContainerPaths.widgetArtworkDirectory))
        // And the store the artwork belongs to is still reported erased: a
        // purge that removed it must say so, and one that could not must not.
        #expect(outcome.erased.contains(.appGroupWidgetSnapshot))
        #expect(outcome.isComplete)
    }

    /// The hermetic groups above prove the purge works; this proves the
    /// production one is pointed at the App Group the widgets and extensions
    /// actually share, rather than at a suite only the tests can see.
    @Test("the production purge addresses the real App Group")
    func productionPurgeAddressesTheRealGroup() throws {
        let staging = try #require(AppGroupAccountPurge.productionStagingSuite())
        let probe = "test.appgroup.production-probe.\(UUID().uuidString)"
        let direct = try #require(UserDefaults(suiteName: AppGroup.identifier))
        direct.set("visible", forKey: probe)
        defer { direct.removeObject(forKey: probe) }

        #expect(staging.string(forKey: probe) == "visible")
        if let root = AppGroupAccountPurge.productionContainerRoot() {
            #expect(root.path(percentEncoded: false).contains(AppGroup.identifier))
        }
    }
}

// MARK: - Stub

/// Downloads that are already gone: this suite is about the App Group, and a
/// download store that answered otherwise would fail the receipt for a reason
/// these tests are not making.
private final class StubDownloadsForAppGroup: DownloadInfoProviding, @unchecked Sendable {
    func downloadedBooks(userId: String) async -> [DownloadedBookInfo] { [] }
    func storedDownloads(userId: String) async -> [DownloadedBookInfo] { [] }
    func totalUsedBytes(userId: String) async -> Int64 { 0 }
    func isDownloaded(bookId: String, userId: String) async -> Bool { false }
    func deleteBookDownload(bookId: String, userId: String) async throws {}
    func deleteAllBookDownloads(userId: String) async throws {}
}
