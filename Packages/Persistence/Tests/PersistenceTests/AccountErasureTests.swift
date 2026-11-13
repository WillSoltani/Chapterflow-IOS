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
        let claimed = AccountErasureRegistry.storeBacked
            + AccountErasureRegistry.externallyBacked
            + AccountErasureRegistry.appGroupBacked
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

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            appGroup: group.purge,
            defaultsSuites: [try #require(UserDefaults(suiteName: "test.erasure.count"))]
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

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let ok = LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            appGroup: group.purge,
            defaultsSuites: [defaults]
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
            resources: resources,
            downloads: StubDownloads(failing: true),
            appGroup: group.purge,
            defaultsSuites: [defaults]
        )
        let partial = await failing.eraseAccountData(accountID: "account-a")
        #expect(!partial.isComplete)
        #expect(partial.failed == [.downloads])
        #expect(!partial.erased.contains(.downloads))
    }

    /// The purge must reach the suite the account's presentation stores actually
    /// write to. `KeyValueStore`, `AppPreferences` and `DailyGoalStore` all
    /// resolve `UserDefaults(suiteName: AppGroup.identifier)` and fall back to
    /// `.standard` only when the group is unavailable, so an erasure that swept
    /// one suite left the other account's reading tone, theme, font scale, audio
    /// speed and daily goal on the device — while reporting a cleared one.
    ///
    /// Nothing about the DEFAULTS is injected here on purpose: the stores are
    /// built exactly as a session builds them, and the erasure resolves its
    /// suites exactly as the composition root leaves it to. The App Group is
    /// hermetic — a test must not erase the real device's widget snapshot — and
    /// the production App Group wiring is pinned separately by
    /// `AppGroupAccountErasureTests.productionPurgeAddressesTheRealGroup` and by
    /// AppFeature's composition guard.
    @Test("the production erasure reaches the defaults the account really writes")
    @MainActor
    func productionErasureReachesTheRealDefaultsSuite() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let namespace = "account-erasure-live-\(UUID().uuidString)"
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: namespace)

        let prefix = "account.\(namespace)."
        let consentKey = AccountErasureRegistry.analyticsConsentKey(namespace: namespace)
        // Cleanup is spelled out rather than taken from production code, so a
        // wrong production suite list cannot also hide the residue.
        let suites = [UserDefaults(suiteName: AppGroup.identifier), .standard].compactMap { $0 }
        defer {
            for suite in suites {
                for key in suite.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                    suite.removeObject(forKey: key)
                }
                suite.removeObject(forKey: consentKey)
            }
        }

        let preferences = AppPreferences(keyPrefix: prefix)
        preferences.readerTheme = .sepia
        preferences.audioSpeed = 1.75
        let keyValue = KeyValueStore(keyPrefix: prefix)
        try keyValue.set(["b1"], forKey: "reader.recentBooks")
        let goals = DailyGoalStore(keyPrefix: prefix)
        goals.dailyGoalMinutes = 30
        // The analytics-consent decision genuinely lives in `.standard`
        // (`UserDefaultsAnalyticsConsentStore`); the key is pinned to that store
        // by SettingsFeature's `AccountLifecycleWireContractTests`.
        UserDefaults.standard.set("granted", forKey: consentKey)

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            appGroup: group.purge
        )
        let receipt = await erasure.eraseAccountData(accountID: "account-a")

        // Re-read through the same stores a next session would use.
        #expect(AppPreferences(keyPrefix: prefix).readerTheme == .system)
        #expect(AppPreferences(keyPrefix: prefix).audioSpeed == 1.0)
        #expect(KeyValueStore(keyPrefix: prefix).value([String].self, forKey: "reader.recentBooks") == nil)
        #expect(DailyGoalStore(keyPrefix: prefix).dailyGoalMinutes == DailyGoalStore.defaultGoalMinutes)
        #expect(UserDefaults.standard.string(forKey: consentKey) == nil)
        #expect(receipt.erased.contains(.accountDefaults))
        #expect(receipt.isComplete)
    }

    /// `.accountDefaults` used to be appended to `erased` unconditionally, right
    /// after a sweep whose result nothing looked at — so a purge that removed
    /// nothing still produced a complete receipt and the flow told the user the
    /// device had been cleared. The claim is now a re-read.
    @Test("defaults the sweep could not remove are reported as unerased")
    @MainActor
    func unremovableDefaultsAreReportedUnerased() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let namespace = "account-erasure-stubborn"
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: namespace)
        let stubborn = try #require(
            StubbornDefaults(suiteName: "test.erasure.stubborn.\(UUID().uuidString)")
        )
        stubborn.set("kept", forKey: "account.\(namespace).readerTheme")

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            appGroup: group.purge,
            defaultsSuites: [stubborn]
        )
        let receipt = await erasure.eraseAccountData(accountID: "account-a")

        #expect(receipt.failed == [.accountDefaults])
        #expect(!receipt.erased.contains(.accountDefaults))
        #expect(!receipt.isComplete)
    }

    /// `.downloads` used to be appended to `erased` whenever
    /// `deleteAllBookDownloads` returned without throwing. It swallows every
    /// per-book outcome with `try?` and throws only when the manager itself is
    /// inactive, so a run in which every single book failed to delete returned
    /// normally and produced a COMPLETE receipt — the entry surface then told
    /// the user "its data removed from this device" over gigabytes of audio and
    /// chapter payloads that were still there. The claim is now a re-read.
    @Test("downloads are reported erased only when the store says they are gone")
    @MainActor
    func downloadsErasureIsMeasuredNotClaimed() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: "account-erasure-dl")
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: SilentlyFailingDownloads(),
            appGroup: group.purge,
            defaultsSuites: [try #require(
                UserDefaults(suiteName: "test.erasure.dl.\(UUID().uuidString)")
            )]
        )

        let receipt = await erasure.eraseAccountData(accountID: "account-a")

        #expect(receipt.failed == [.downloads])
        #expect(!receipt.erased.contains(.downloads))
        #expect(!receipt.isComplete)
    }

    @Test("without a download provider the files are reported unerased, never erased")
    @MainActor
    func missingDownloadProviderFailsHonestly() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: "account-erasure-nodl")
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: nil,
            appGroup: group.purge,
            defaultsSuites: [try #require(UserDefaults(suiteName: "test.erasure.nodl"))]
        )
        let receipt = await erasure.eraseAccountData(accountID: "account-a")
        #expect(receipt.failed == [.downloads])
        #expect(!receipt.isComplete)
    }

    // MARK: - The book-cover cache (V5-20, CL-176)

    @Test("the cover cache is reported erased only after its injected eraser returns")
    @MainActor
    func bookArtworkCacheIsReportedOnlyAfterItsEraser() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "account-erasure-covers")
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let gate = CoverCacheEraserGate()
        let erasure = LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            appGroup: group.purge,
            defaultsSuites: [group.suite],
            eraseBookArtworkCache: { await gate.pass() }
        )
        let finished = CoverCacheFlag()
        let running = Task { @MainActor in
            let receipt = await erasure.eraseAccountData(accountID: "account-a")
            finished.value = true
            return receipt
        }

        #expect(await gate.waitUntilEntered(), "the erasure never ran the injected cover-cache eraser")
        // A second of the eraser holding: an erasure that does not wait for
        // it finishes well inside this.
        for _ in 0..<100 where !finished.value { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(!finished.value, "the erasure returned while the cover-cache eraser had not")
        await gate.release()
        let receipt = await running.value

        #expect(receipt.erased.contains(.bookArtworkCache))
        #expect(!receipt.failed.contains(.bookArtworkCache))
        #expect(await gate.entered == 1)
        #expect(AccountErasureRegistry.externallyBacked.contains(.bookArtworkCache))
    }

    // MARK: - The imported-capture inbox (CL-099)

    /// The inbox lives in the account's own store as an ``AccountScopedCache``
    /// row, so ``AccountLocalStore/accountScopedCache`` is the claim that covers
    /// it. Measured by re-reading the inbox after the production erasure,
    /// keyed by the same id the erasure is handed.
    @Test("account erasure re-reads the imported-capture inbox empty")
    @MainActor
    func erasureEmptiesTheImportedCaptureInbox() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let namespace = "account-erasure-captures"
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: namespace)
        let suiteName = "test.erasure.captures.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let legacy = KeyValueStore(defaults: defaults, keyPrefix: "account.\(namespace).")
        let inbox = try #require(ImportedCaptureInbox(
            accountStore: resources, accountID: "account-a", legacyStore: legacy
        ))
        let held = ImportedCapture(
            id: "erasure-capture",
            kind: .text,
            text: "a passage the reader kept",
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            importedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
        #expect(inbox.insert(held) == .imported)

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            appGroup: group.purge,
            defaultsSuites: [defaults]
        ).eraseAccountData(accountID: "account-a")

        #expect(receipt.erased.contains(.accountScopedCache))
        let reread = try #require(ImportedCaptureInbox(
            accountStore: resources, accountID: "account-a", legacyStore: legacy
        ))
        #expect(reread.storedIDs() == [])
        #expect(reread.all().isEmpty)
        let key = AccountScopedCache.key(userId: "account-a", name: ImportedCaptureInbox.storeKey)
        #expect(try ModelContext(resources.controller.container).fetchCount(
            FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        ) == 0)
    }

    // MARK: - The pending analytics opt-out (V4-08)

    /// An opt-out the server never confirmed is kept per account namespace
    /// (`UserDefaultsAnalyticsConsentStore`, CoreKit) so a relaunch keeps
    /// retrying it. It is the account's data: erasure removes it, by re-read,
    /// and leaves another account's pending opt-out alone. The key's spelling is
    /// pinned against the CoreKit writer by SettingsFeature's
    /// `AnalyticsConsentStateTests.pendingOptOutSurvivesRelaunchAndRetries`.
    @Test("account erasure removes the pending analytics opt-out, and only this account's")
    @MainActor
    func pendingAnalyticsOptOutKeyIsErased() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let namespace = "account-erasure-pending-opt-out"
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: namespace)
        let suiteName = "test.erasure.pending.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pendingKey = AccountErasureRegistry.analyticsOptOutPendingKey(namespace: namespace)
        let otherKey = AccountErasureRegistry.analyticsOptOutPendingKey(namespace: "account-erasure-other")
        #expect(pendingKey == "com.chapterflow.privacy.analyticsOptOutPending.\(namespace)")
        defaults.set(true, forKey: pendingKey)
        defaults.set(true, forKey: otherKey)

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let receipt = await LiveAccountErasure(
            resources: resources,
            downloads: StubDownloads(),
            appGroup: group.purge,
            defaultsSuites: [defaults]
        ).eraseAccountData(accountID: "account-a")

        #expect(receipt.erased.contains(.accountDefaults))
        #expect(defaults.object(forKey: pendingKey) == nil, "the deleted account's pending opt-out must go")
        #expect(defaults.object(forKey: otherKey) != nil, "another account's pending opt-out is not this account's")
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

/// The shape a total download-deletion failure really has: every per-book
/// delete failed, `deleteAllBookDownloads` swallowed all of them and returned
/// normally, and the bytes are still on the device.
private final class SilentlyFailingDownloads: DownloadInfoProviding, @unchecked Sendable {
    private static let kept = DownloadedBookInfo(
        bookId: "b1", title: "Still here", totalBytes: 2_000_000_000, downloadedAt: nil
    )
    func downloadedBooks(userId: String) async -> [DownloadedBookInfo] { [Self.kept] }
    func storedDownloads(userId: String) async -> [DownloadedBookInfo] { [Self.kept] }
    func totalUsedBytes(userId: String) async -> Int64 { Self.kept.totalBytes }
    func isDownloaded(bookId: String, userId: String) async -> Bool { true }
    func deleteBookDownload(bookId: String, userId: String) async throws {}
    func deleteAllBookDownloads(userId: String) async throws {}
}

private enum StubDownloadError: Error { case refused }

/// A suite that keeps whatever it is given: the shape of a key the sweep cannot
/// reach. It exists so the receipt's `.accountDefaults` claim is proved to come
/// from a measurement rather than from the sweep having run.
private final class StubbornDefaults: UserDefaults {
    override func removeObject(forKey defaultName: String) {}
}

// MARK: - Cover-cache eraser seam

/// An injected cover-cache eraser that holds until released, so a test can
/// see what the erasure reports while the eraser has not returned.
actor CoverCacheEraserGate {
    private(set) var entered = 0
    private var held = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        entered += 1
        guard held else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        held = false
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }

    /// Bounded: `false` when the eraser was never called within ten seconds.
    func waitUntilEntered() async -> Bool {
        for _ in 0..<1_000 where entered == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return entered > 0
    }
}

@MainActor
final class CoverCacheFlag {
    var value = false
}
