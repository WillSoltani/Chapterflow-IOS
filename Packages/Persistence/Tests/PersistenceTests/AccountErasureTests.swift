import Foundation
import SwiftData
import Testing
@testable import Persistence

@Suite("Account erasure")
struct AccountErasureTests {

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "cf-account-erasure-tests-\(UUID().uuidString)"
        )
    }

    // MARK: - Exhaustiveness

    @Test("the erasure sweep covers every model in the shipping schema")
    func sweepCoversShippingSchema() {
        let shipping = Set(PersistenceSchemaV8.models.map { String(describing: $0) })
        let swept = Set(UserDataWipe.accountPrivateStoreModelNames)
        // A model added to the schema and not to the sweep would survive an
        // account deletion that told the user everything was removed.
        #expect(shipping.subtracting(swept).isEmpty)
        #expect(swept.subtracting(shipping).isEmpty)
    }

    @Test("every account-owned store is claimed by exactly one erasure mechanism")
    func everyStoreHasAnEraser() {
        let claimed = AccountErasureRegistry.storeBacked + AccountErasureRegistry.externallyBacked
        #expect(Set(claimed) == Set(AccountLocalStore.allCases))
        #expect(claimed.count == AccountLocalStore.allCases.count)
    }

    // MARK: - Store erasure

    @Test("erasure removes rows no userId filter can reach")
    @MainActor
    func erasureRemovesRowsWithoutAccountColumn() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: "account-erasure-a")
        let context = resources.controller.mainContext
        let accountID = "account-a"

        // Account-columned work the userId wipe already reached.
        context.insert(PendingMutation(
            userId: accountID,
            kindRaw: MutationKind.progressCursor.rawValue,
            payloadJSON: "{}"
        ))
        // The reader's own notes: no account column at all.
        context.insert(LocalAnnotation(
            bookId: "b1", chapterId: "c1", type: "note", content: "a private note"
        ))
        // The notebook's own outbox, keyed outside both prefixes the userId
        // wipe deletes.
        context.insert(CachedKeyValue(
            key: "notebook.pendingMutations.\(accountID)", value: "[{}]"
        ))
        context.insert(CachedAskThread(
            threadId: "\(accountID):b1", userId: accountID, bookId: "b1"
        ))
        context.insert(PendingReviewGrade(
            cardId: "card-1",
            rating: 3,
            reviewedAt: "2026-08-24T00:00:00Z",
            optimisticStability: 1.0,
            optimisticDifficulty: 5.0,
            optimisticDueAt: "2026-08-25T00:00:00Z"
        ))
        try context.save()

        try UserDataWipe.eraseAccountPrivateStore(userId: accountID, resources: resources)

        #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<LocalAnnotation>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<CachedKeyValue>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<CachedAskThread>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<PendingReviewGrade>()) == 0)
    }

    @Test("erasing one account leaves another account's store untouched")
    @MainActor
    func erasureIsIsolatedToOneAccount() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let a = try await loader.load(storageNamespace: "account-erasure-isolated-a")
        let b = try await loader.load(storageNamespace: "account-erasure-isolated-b")

        for (resources, uid) in [(a, "account-a"), (b, "account-b")] {
            let ctx = resources.controller.mainContext
            ctx.insert(PendingMutation(
                userId: uid, kindRaw: MutationKind.progressCursor.rawValue, payloadJSON: "{}"
            ))
            ctx.insert(LocalAnnotation(bookId: "b1", chapterId: "c1", type: "note"))
            try ctx.save()
        }

        try UserDataWipe.eraseAccountPrivateStore(userId: "account-a", resources: a)

        #expect(try a.controller.mainContext.fetchCount(FetchDescriptor<PendingMutation>()) == 0)
        #expect(try b.controller.mainContext.fetchCount(FetchDescriptor<PendingMutation>()) == 1)
        #expect(try b.controller.mainContext.fetchCount(FetchDescriptor<LocalAnnotation>()) == 1)
    }

    // MARK: - LiveAccountErasure

    @Test("unsynced count is measured, and unknown is not reported as none")
    @MainActor
    func unsyncedCountIsMeasured() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: "account-erasure-count")
        let context = resources.controller.mainContext
        for _ in 0..<3 {
            context.insert(PendingMutation(
                userId: "account-a",
                kindRaw: MutationKind.progressCursor.rawValue,
                payloadJSON: "{}"
            ))
        }
        // Another account's queued write is not this account's disclosure.
        context.insert(PendingMutation(
            userId: "account-b", kindRaw: MutationKind.progressCursor.rawValue, payloadJSON: "{}"
        ))
        try context.save()

        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            defaults: try #require(UserDefaults(suiteName: "test.erasure.count"))
        )
        #expect(erasure.unsyncedWriteCount(accountID: "account-a") == 3)
    }

    @Test("a full erasure reports every store, and a download failure is not hidden")
    @MainActor
    func receiptNamesWhatWasAndWasNotErased() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let namespace = "account-erasure-receipt"
        let resources = try await loader.load(storageNamespace: namespace)
        let defaults = try #require(UserDefaults(suiteName: "test.erasure.receipt.\(UUID().uuidString)"))
        defaults.set("kept", forKey: "account.\(namespace).readerTheme")
        defaults.set("granted", forKey: AccountErasureRegistry.analyticsConsentKey(namespace: namespace))
        defaults.set("other", forKey: "account.some-other-namespace.readerTheme")

        let ok = LiveAccountErasure(
            resources: resources, downloads: StubDownloads(), defaults: defaults
        )
        let receipt = await ok.eraseAccountData(accountID: "account-a")
        #expect(receipt.isComplete)
        #expect(receipt.failed.isEmpty)
        #expect(Set(receipt.erased) == Set(AccountLocalStore.allCases))
        #expect(defaults.string(forKey: "account.\(namespace).readerTheme") == nil)
        #expect(defaults.string(
            forKey: AccountErasureRegistry.analyticsConsentKey(namespace: namespace)
        ) == nil)
        // Another namespace's defaults are not this account's to remove.
        #expect(defaults.string(forKey: "account.some-other-namespace.readerTheme") == "other")

        let failing = LiveAccountErasure(
            resources: resources, downloads: StubDownloads(failing: true), defaults: defaults
        )
        let partial = await failing.eraseAccountData(accountID: "account-a")
        #expect(!partial.isComplete)
        #expect(partial.failed == [.downloads])
        #expect(!partial.erased.contains(.downloads))
    }

    @Test("without a download provider the files are reported unerased, never erased")
    @MainActor
    func missingDownloadProviderFailsHonestly() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: "account-erasure-nodl")
        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: nil,
            defaults: try #require(UserDefaults(suiteName: "test.erasure.nodl"))
        )
        let receipt = await erasure.eraseAccountData(accountID: "account-a")
        #expect(receipt.failed == [.downloads])
        #expect(!receipt.isComplete)
    }
}

// MARK: - Stub

private final class StubDownloads: DownloadInfoProviding, @unchecked Sendable {
    // concurrency-invariant: `failing` is set once at construction and only read
    // thereafter, so no mutation crosses an isolation domain.
    private let failing: Bool
    init(failing: Bool = false) { self.failing = failing }

    func downloadedBooks(userId: String) async -> [DownloadedBookInfo] { [] }
    func storedDownloads(userId: String) async -> [DownloadedBookInfo] { [] }
    func totalUsedBytes(userId: String) async -> Int64 { 0 }
    func isDownloaded(bookId: String, userId: String) async -> Bool { false }
    func deleteBookDownload(bookId: String, userId: String) async throws {
        if failing { throw StubDownloadError.refused }
    }
    func deleteAllBookDownloads(userId: String) async throws {
        if failing { throw StubDownloadError.refused }
    }
}

private enum StubDownloadError: Error { case refused }
