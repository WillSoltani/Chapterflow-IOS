import Foundation
import Testing
@testable import Persistence

// MARK: - Data protection seam (CR1-release-binary-hygiene-08, red-team K)

/// Every location `docs/ios/DATA-PROTECTION.md` lists as set by the app is
/// opened through ``StoreProtection`` with `completeUntilFirstUserAuthentication`.
/// The test records the requested class per path; the Simulator and macOS do not
/// enforce file protection, so a locked device's refusal is UNEVALUABLE here.
@Suite("Store protection", .serialized)
struct StoreProtectionTests {

    @Test("the app store, account directory and store, and both Downloads roots get the documented class")
    func everyStoreLocationIsOpenedWithTheDocumentedClass() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-protect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let appStore = root.appending(path: "ChapterFlow.store")
        let appDownloads = root.appending(path: "Downloads", directoryHint: .isDirectory)
        let accounts = root.appending(path: "accounts", directoryHint: .isDirectory)
        let namespaceRoot = accounts.appending(path: "ns-a", directoryHint: .isDirectory)

        let recorder = StoreProtection.Recorder()
        try await StoreProtection.$recorder.withValue(recorder) {
            _ = try await DefaultAppPersistenceLoader(storage: .privateStore(appStore), downloadRoot: appDownloads).load()
            _ = try await DefaultAccountPersistenceLoader(accountsRoot: accounts).load(storageNamespace: "ns-a")
        }

        let expected: [StoreProtection.Application] = [
            .init(path: appStore.path, location: .store, protection: .completeUntilFirstUserAuthentication),
            .init(path: appDownloads.path, location: .directory, protection: .completeUntilFirstUserAuthentication),
            .init(path: namespaceRoot.path, location: .directory, protection: .completeUntilFirstUserAuthentication),
            .init(
                path: namespaceRoot.appending(path: "ChapterFlow.private.store").path,
                location: .store,
                protection: .completeUntilFirstUserAuthentication
            ),
            .init(
                path: namespaceRoot.appending(path: "Downloads", directoryHint: .isDirectory).path,
                location: .directory,
                protection: .completeUntilFirstUserAuthentication
            ),
        ]
        #expect(Set(recorder.applications.map(\.path)) == Set(expected.map(\.path)))
        for application in expected {
            #expect(recorder.applications.contains(application), "missing or wrong class: \(application.path)")
        }
        #expect(recorder.applications.allSatisfy { $0.protection == StoreProtection.storeClass })
        #expect(StoreProtection.storeClass == .completeUntilFirstUserAuthentication)
    }

    @Test("an in-memory store has no file to protect and records nothing")
    func inMemoryRecordsNothing() throws {
        let recorder = StoreProtection.Recorder()
        try StoreProtection.$recorder.withValue(recorder) {
            _ = try PersistenceController.makeDefault(storage: .inMemory)
        }
        #expect(recorder.applications.isEmpty)
    }
}
