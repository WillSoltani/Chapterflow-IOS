import Foundation
import SwiftData
import Testing
@testable import Persistence

/// The purge that finishes what an interrupted deletion left behind.
///
/// It runs on a launch where the account is already signed out and none of its
/// live collaborators exist, so it removes the namespace directory outright
/// rather than going store by store — and reports what a re-read found, never
/// what the calls returned.
@Suite("Account storage purge")
@MainActor
struct AccountStoragePurgeTests {

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "cf-account-storage-purge-\(UUID().uuidString)"
        )
    }

    @Test("the purge removes the account's store, its downloads and its defaults")
    func purgeRemovesEverythingTheNamespaceOwns() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let namespace = "account-v1-purged"
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        let resources = try await loader.load(storageNamespace: namespace)
        let context = resources.controller.mainContext
        context.insert(PendingMutation(
            userId: "account-a",
            kindRaw: MutationKind.progressCursor.rawValue,
            payloadJSON: "{}"
        ))
        context.insert(LocalAnnotation(bookId: "b1", chapterId: "c1", type: "note"))
        try context.save()
        _ = try resources.downloadFileStore.write(Data("audio".utf8), named: "segment.m4a")

        let suite = try #require(
            UserDefaults(suiteName: "test.storagepurge.\(UUID().uuidString)")
        )
        suite.set("sepia", forKey: "account.\(namespace).readerTheme")
        suite.set("granted", forKey: AccountErasureRegistry.analyticsConsentKey(namespace: namespace))
        suite.set("other", forKey: "account.some-other-namespace.readerTheme")

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let purge = AccountStoragePurge(
            accountsRoot: root, defaultsSuites: [suite], appGroup: group.purge
        )
        let cleared = await purge.purge(storageNamespace: namespace, accountID: erasedAccountSubject)

        #expect(cleared)
        let namespaceRoot = root.appending(path: namespace, directoryHint: .isDirectory)
        #expect(!FileManager.default.fileExists(atPath: namespaceRoot.path(percentEncoded: false)))
        #expect(suite.string(forKey: "account.\(namespace).readerTheme") == nil)
        #expect(suite.string(
            forKey: AccountErasureRegistry.analyticsConsentKey(namespace: namespace)
        ) == nil)
        // Another namespace's keys are not this account's to remove.
        #expect(suite.string(forKey: "account.some-other-namespace.readerTheme") == "other")
    }

    @Test("purging one namespace leaves another account's storage untouched")
    func purgeIsIsolatedToOneNamespace() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        _ = try await loader.load(storageNamespace: "account-v1-gone")
        let kept = try await loader.load(storageNamespace: "account-v1-kept")
        kept.controller.mainContext.insert(
            LocalAnnotation(bookId: "b1", chapterId: "c1", type: "note")
        )
        try kept.controller.mainContext.save()

        let suite = try #require(
            UserDefaults(suiteName: "test.storagepurge.iso.\(UUID().uuidString)")
        )
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let purge = AccountStoragePurge(
            accountsRoot: root, defaultsSuites: [suite], appGroup: group.purge
        )
        #expect(await purge.purge(storageNamespace: "account-v1-gone", accountID: erasedAccountSubject))

        let keptRoot = root.appending(path: "account-v1-kept", directoryHint: .isDirectory)
        #expect(FileManager.default.fileExists(atPath: keptRoot.path(percentEncoded: false)))
        #expect(try kept.controller.mainContext.fetchCount(FetchDescriptor<LocalAnnotation>()) == 1)
    }

    @Test("a namespace the loader would refuse to open is not a directory this removes")
    func invalidNamespaceIsRefused() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = try #require(
            UserDefaults(suiteName: "test.storagepurge.invalid.\(UUID().uuidString)")
        )
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let purge = AccountStoragePurge(
            accountsRoot: root, defaultsSuites: [suite], appGroup: group.purge
        )

        // Refused, and reported as still owed rather than quietly settled.
        #expect(await purge.purge(storageNamespace: "../escape", accountID: erasedAccountSubject) == false)
        #expect(await purge.purge(storageNamespace: "", accountID: erasedAccountSubject) == false)
        #expect(FileManager.default.fileExists(atPath: root.path(percentEncoded: false)))
    }

    /// The namespace directory is not the whole account. What the account
    /// published into the shared App Group is addressed by the group
    /// identifier, so a launch that removed only the namespace left the widget
    /// snapshot — the streak, the due-review count, the continue-reading book —
    /// on a device whose owner had been told the account was deleted.
    @Test("the purge a launch inherits clears the App Group too")
    func inheritedPurgeClearsTheAppGroup() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let namespace = "account-v1-appgroup"
        let loader = DefaultAccountPersistenceLoader(accountsRoot: root)
        _ = try await loader.load(storageNamespace: namespace)

        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        await group.writer.publishImmediately(SharedAppStateSnapshot(
            streakDays: 12,
            continueBookId: "atomic-habits",
            continueBookTitle: "Atomic Habits",
            continueChapterNumber: 3,
            dueReviewCount: 7
        ))
        group.outbox.write(PendingExtensionItem(kind: .text, text: "a saved passage", attribution: .account(fingerprint: AccountFingerprint.of(accountSubject: "account-a"))))
        #expect(group.reader.load().continueBookTitle == "Atomic Habits")

        let suite = try #require(
            UserDefaults(suiteName: "test.storagepurge.appgroup.\(UUID().uuidString)")
        )
        let purge = AccountStoragePurge(
            accountsRoot: root, defaultsSuites: [suite], appGroup: group.purge
        )
        #expect(await purge.purge(storageNamespace: namespace, accountID: erasedAccountSubject))

        #expect(group.reader.load().continueBookId == nil)
        #expect(group.reader.load().streakDays == 0)
        #expect(group.reader.load().dueReviewCount == 0)
        #expect(group.outbox.readAll().isEmpty)
        #expect(group.widgets.reloadCount == 1)
    }

    /// The debt is settled on a measurement of the WHOLE account. An App Group
    /// this launch cannot address is not an App Group it cleared, so the debt
    /// stays owed and the next launch tries again.
    @Test("an unreachable App Group keeps the purge owed")
    func unreachableAppGroupKeepsTheDebtOwed() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = try #require(
            UserDefaults(suiteName: "test.storagepurge.unreachable.\(UUID().uuidString)")
        )
        let unreachable = AppGroupAccountPurge(
            sharedState: SharedStateWriter(
                suiteName: "test.storagepurge.unreachable.writer.\(UUID().uuidString)",
                debounceInterval: 0
            ),
            staging: nil,
            containerRoot: nil,
            widgets: WidgetRefreshSpy()
        )
        let purge = AccountStoragePurge(
            accountsRoot: root, defaultsSuites: [suite], appGroup: unreachable
        )

        #expect(await purge.purge(storageNamespace: "account-v1-unreachable", accountID: erasedAccountSubject) == false)
    }

    @Test("the launch purge erases the cover cache, and settles only after the eraser returns")
    func launchPurgeErasesTheCoverCache() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let gate = CoverCacheEraserGate()
        let purge = AccountStoragePurge(
            accountsRoot: root, defaultsSuites: [group.suite], appGroup: group.purge,
            eraseBookArtworkCache: { await gate.pass() }
        )
        let finished = CoverCacheFlag()
        let running = Task { @MainActor in
            let settled = await purge.purge(storageNamespace: "account-v1-covers", accountID: erasedAccountSubject)
            finished.value = true
            return settled
        }

        #expect(await gate.waitUntilEntered(), "the launch purge never ran the injected cover-cache eraser")
        // A second of the eraser holding: an erasure that does not wait for
        // it finishes well inside this.
        for _ in 0..<100 where !finished.value { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(!finished.value, "the launch purge answered while the cover-cache eraser had not returned")
        await gate.release()

        #expect(await running.value)
        #expect(await gate.entered == 1)
    }

    @Test("a namespace with nothing left on disk is clear, not owed forever")
    func alreadyCleanNamespaceSettles() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = try #require(
            UserDefaults(suiteName: "test.storagepurge.clean.\(UUID().uuidString)")
        )
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let purge = AccountStoragePurge(
            accountsRoot: root, defaultsSuites: [suite], appGroup: group.purge
        )
        #expect(await purge.purge(storageNamespace: "account-v1-never-existed", accountID: erasedAccountSubject))
    }
}
