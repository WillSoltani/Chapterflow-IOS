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

    private enum ProtectionFailure: Error {
        case refused
    }

    @Test("a protection write failure is recorded after the attempt", arguments: [
        StoreProtection.Location.directory, .store,
    ])
    func aFailedProtectionIsRecordedAsNotApplied(location: StoreProtection.Location) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-protect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = root.appending(path: "test.store")
        let failedPath = location == .store ? store.path + "-wal" : root.path
        if location == .store {
            for suffix in ["", "-wal", "-shm"] {
                try Data().write(to: URL(fileURLWithPath: store.path + suffix))
            }
        }

        let recorder = StoreProtection.Recorder()
        let protector: StoreProtection.Protector = { path, protection in
            #expect(protection == StoreProtection.storeClass)
            #expect(recorder.applications.isEmpty, "the write must finish before the result is recorded")
            if path == failedPath { throw ProtectionFailure.refused }
        }
        StoreProtection.$recorder.withValue(recorder) {
            StoreProtection.$protector.withValue(protector) {
                switch location {
                case .directory: StoreProtection.protectDirectory(at: root)
                case .store: StoreProtection.protectStore(at: store)
                }
            }
        }

        #expect(recorder.applications.count == 1)
        let application = try #require(recorder.applications.first)
        guard case .failed(let error) = application.outcome else {
            Issue.record("Expected a failed protection outcome for \(location)")
            return
        }
        #expect(error as? ProtectionFailure == .refused)
    }

    #if !os(iOS)
    @Test("a host without iOS file protection records it as not enforced")
    func nonIOSDirectoryProtectionIsRecordedAsNotEnforced() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-protect-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recorder = StoreProtection.Recorder()
        StoreProtection.$recorder.withValue(recorder) {
            StoreProtection.protectDirectory(at: root)
        }

        let application = try #require(recorder.applications.first)
        guard case .notEnforced = application.outcome else {
            Issue.record("Expected a not-enforced protection outcome")
            return
        }
    }
    #endif

    @Test("an in-memory store has no file to protect and records nothing")
    func inMemoryRecordsNothing() throws {
        let recorder = StoreProtection.Recorder()
        try StoreProtection.$recorder.withValue(recorder) {
            _ = try PersistenceController.makeDefault(storage: .inMemory)
        }
        #expect(recorder.applications.isEmpty)
    }
}
