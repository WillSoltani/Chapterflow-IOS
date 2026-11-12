import Foundation
import Testing
@testable import Persistence

/// W5-SIGNIN-ACCOUNT stage 4: what an erasure may claim about the staged
/// captures it keeps (CAPTURE-RESIDUE, CL-029, red-team X), whose files it
/// removes from the shared download tree (SHARED-DL, CL-162, red-team Y), and
/// when a download store counts as erased (V1-06).
@Suite("Account erasure — residue, shared downloads, measured downloads")
@MainActor
struct AccountErasureResidueTests {

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "cf-erasure-residue-\(UUID().uuidString)")
    }

    private func capture(_ text: String, _ attribution: CaptureAttribution) -> PendingExtensionItem {
        PendingExtensionItem(kind: .text, text: text, attribution: attribution)
    }

    // MARK: - CAPTURE-RESIDUE (X)

    @Test("unattributed staged captures are counted, and a receipt that keeps them is not complete")
    func unattributedCapturesAreCountedNotClaimedErased() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "residue-a")
        let otherAccount = AccountFingerprint.of(accountSubject: "account-b")
        group.outbox.write(capture("mine", .account(fingerprint: erasedAccountFingerprint)))
        group.outbox.write(capture("no account published", .unattributed(.noPublishedIdentity)))
        group.outbox.write(capture("from before stamping", .unattributed(.legacyUnstamped)))
        group.outbox.write(capture("theirs", .account(fingerprint: otherAccount)))

        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: MeasuredDownloads(reading: .measured([])),
            appGroup: group.purge,
            defaultsSuites: [group.suite]
        ).eraseAccountData(accountID: erasedAccountSubject)

        // Every store this account owns was removed...
        #expect(receipt.ownedStoresErased)
        #expect(receipt.failed.isEmpty)
        // ...and the two rows nobody can say were not this account's are
        // counted and disclosed, so the receipt does not call the device clear.
        #expect(receipt.unattributedCaptureResidue == 2)
        #expect(!receipt.isComplete)
        // Another account's capture is its own: kept, and not residue.
        let left = group.outbox.readAll().map(\.text)
        #expect(Set(left) == ["no account published", "from before stamping", "theirs"])
    }

    @Test("the in-session erasure purges captures staged inside the account's window and discloses the rest")
    func inWindowCapturesArePurgedOutsideOnesStayResidue() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "residue-window")
        // Staged before this account's session opened: outside its window.
        group.outbox.write(PendingExtensionItem(
            kind: .text, text: "before the session", createdAt: Date(timeIntervalSinceNow: -3_600),
            attribution: .unattributed(.noPublishedIdentity)
        ))
        // The session opens; a scope failure clears the key, and a capture is
        // staged unattributed inside the still-open window.
        let identity = SharedCaptureIdentityStore(suiteName: group.suiteName)
        #expect(identity.publish(accountSubject: erasedAccountSubject))
        #expect(identity.clear())
        group.outbox.write(capture("inside the session", .unattributed(.noPublishedIdentity)))

        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: MeasuredDownloads(reading: .measured([])),
            appGroup: group.purge,
            defaultsSuites: [group.suite]
        ).eraseAccountData(accountID: erasedAccountSubject)

        #expect(group.outbox.readAll().map(\.text) == ["before the session"])
        #expect(receipt.ownedStoresErased)
        #expect(receipt.unattributedCaptureResidue == 1)
        #expect(!receipt.isComplete)
        #expect(identity.sessionWindows() == [])
    }

    @Test("with no unattributed capture left, the receipt is complete")
    func noResidueIsAComplete() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        group.outbox.write(capture("mine", .account(fingerprint: erasedAccountFingerprint)))
        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint, storageNamespace: "residue-none")
        #expect(outcome.isComplete)
        #expect(outcome.unattributedCaptureResidue == 0)
    }

    @Test("a residue that could not be read is unknown, never zero")
    func unreadableResidueIsUnknown() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        group.suite.set(Data("not a json array".utf8), forKey: ExtensionOutbox.outboxKey)
        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint, storageNamespace: "residue-unread")
        #expect(outcome.unattributedCaptureResidue == nil)
        #expect(AccountErasureReceipt(
            erased: AccountLocalStore.allCases, failed: [], unattributedCaptureResidue: outcome.unattributedCaptureResidue
        ).isComplete == false)

        let unaddressable = AppGroupAccountPurge(
            sharedState: SharedStateWriter(suiteName: "test.residue.none.\(UUID().uuidString)", debounceInterval: 0),
            staging: nil,
            containerRoot: nil,
            widgets: WidgetRefreshSpy()
        )
        #expect(unaddressable.unattributedCaptureResidue() == nil)
    }

    @Test("the launch purge settles on the account's stores, and reads the residue beside them")
    func launchPurgeResidueNeverHoldsTheDebt() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        group.outbox.write(capture("no account published", .unattributed(.noPublishedIdentity)))
        let purge = AccountStoragePurge(accountsRoot: root, defaultsSuites: [group.suite], appGroup: group.purge)

        #expect(await purge.purge(storageNamespace: "residue-launch", accountID: erasedAccountSubject))
        #expect(purge.unattributedCaptureResidue() == 1)
    }

    @Test("the erasure enumeration names the Spotlight index it cannot reach")
    func spotlightIsAnExplicitExclusion() {
        // SPOTLIGHT (CL-161): the index is removed by AppFeature on every
        // session end and whenever a launch finds an owed purge; the
        // enumeration says so instead of leaving it unnamed.
        #expect(AccountErasureExclusion.allCases.contains(.spotlightIndex))
        #expect(AccountErasureReceipt(erased: [], failed: []).excluded.contains(.spotlightIndex))
    }

    // MARK: - SHARED-DL (Y)

    @Test("an account's erasure removes only its own subtree of the shared download tree")
    func sharedDownloadsPurgeRemovesOnlyTheErasedNamespace() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "shared-dl-a")
        let mine = group.url(AppGroupContainerPaths.sharedDownloadsSubtree(storageNamespace: "shared-dl-a"))
            .appending(path: "Downloads")
        let theirs = group.url(AppGroupContainerPaths.sharedDownloadsSubtree(storageNamespace: "shared-dl-b"))
            .appending(path: "Downloads")
        for directory in [mine, theirs] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: directory.appending(path: "chapter-1.m4a"))
        }

        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: MeasuredDownloads(reading: .measured([])),
            appGroup: group.purge,
            defaultsSuites: [group.suite]
        ).eraseAccountData(accountID: erasedAccountSubject)

        #expect(receipt.erased.contains(.appGroupSharedDownloads))
        #expect(!group.exists(AppGroupContainerPaths.sharedDownloadsSubtree(storageNamespace: "shared-dl-a")))
        #expect(FileManager.default.fileExists(
            atPath: theirs.appending(path: "chapter-1.m4a").path(percentEncoded: false)
        ))
    }

    @Test("a purge that names no namespace removes nothing from the shared tree and claims nothing")
    func namelessPurgeTakesNoAccountsFiles() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let theirs = group.url(AppGroupContainerPaths.sharedDownloadsSubtree(storageNamespace: "shared-dl-b"))
        try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: theirs.appending(path: "chapter-1.m4a"))

        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint)

        #expect(outcome.failed.contains(.appGroupSharedDownloads))
        #expect(FileManager.default.fileExists(
            atPath: theirs.appending(path: "chapter-1.m4a").path(percentEncoded: false)
        ))
    }

    @Test("the shared store refuses a namespace no account could have")
    func sharedStoreRefusesAnInvalidNamespace() {
        #expect(throws: (any Error).self) { try FileStore.appGroup(storageNamespace: "../escape") }
        #expect(throws: (any Error).self) { try FileStore.appGroup(storageNamespace: "") }
    }

    // MARK: - V1-06

    @Test("a download inventory that cannot be read is never verified erased")
    func unreadableDownloadInventoryIsNeverVerifiedErased() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "v106-unreadable")

        // The legacy reads answer [] and 0 for an unreadable inventory, which is
        // what a cleared device reads as. Only the measured read can say so.
        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: MeasuredDownloads(reading: .unavailable),
            appGroup: group.purge,
            defaultsSuites: [group.suite]
        ).eraseAccountData(accountID: erasedAccountSubject)

        #expect(receipt.failed.contains(.downloads))
        #expect(!receipt.erased.contains(.downloads))
        #expect(!receipt.ownedStoresErased)
    }

    @Test("a download inventory measured empty is erased")
    func measuredEmptyInventoryIsErased() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "v106-measured")
        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: MeasuredDownloads(reading: .measured([])),
            appGroup: group.purge,
            defaultsSuites: [group.suite]
        ).eraseAccountData(accountID: erasedAccountSubject)
        #expect(receipt.erased.contains(.downloads))
    }
}

/// A download provider whose legacy reads collapse to empty and zero, as
/// `DownloadManager`'s do, and whose measured read answers what the test says.
private final class MeasuredDownloads: DownloadInfoProviding, @unchecked Sendable {
    // concurrency-invariant: `reading` is set once at construction and only
    // read thereafter.
    private let reading: DownloadInventoryReading
    init(reading: DownloadInventoryReading) { self.reading = reading }

    func downloadedBooks(userId: String) async -> [DownloadedBookInfo] { [] }
    func storedDownloads(userId: String) async -> [DownloadedBookInfo] { [] }
    func totalUsedBytes(userId: String) async -> Int64 { 0 }
    func isDownloaded(bookId: String, userId: String) async -> Bool { false }
    func deleteBookDownload(bookId: String, userId: String) async throws {}
    func deleteAllBookDownloads(userId: String) async throws {}
    func readStoredDownloads(userId: String) async -> DownloadInventoryReading { reading }
}
