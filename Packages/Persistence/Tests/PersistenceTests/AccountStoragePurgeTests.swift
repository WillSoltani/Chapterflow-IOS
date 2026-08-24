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

        let purge = AccountStoragePurge(accountsRoot: root, defaultsSuites: [suite])
        let cleared = await purge.purge(storageNamespace: namespace)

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
        let purge = AccountStoragePurge(accountsRoot: root, defaultsSuites: [suite])
        #expect(await purge.purge(storageNamespace: "account-v1-gone"))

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
        let purge = AccountStoragePurge(accountsRoot: root, defaultsSuites: [suite])

        // Refused, and reported as still owed rather than quietly settled.
        #expect(await purge.purge(storageNamespace: "../escape") == false)
        #expect(await purge.purge(storageNamespace: "") == false)
        #expect(FileManager.default.fileExists(atPath: root.path(percentEncoded: false)))
    }

    @Test("a namespace with nothing left on disk is clear, not owed forever")
    func alreadyCleanNamespaceSettles() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = try #require(
            UserDefaults(suiteName: "test.storagepurge.clean.\(UUID().uuidString)")
        )
        let purge = AccountStoragePurge(accountsRoot: root, defaultsSuites: [suite])
        #expect(await purge.purge(storageNamespace: "account-v1-never-existed"))
    }
}
