import Foundation
import SwiftData
import Testing
import LibraryFeature
import Networking
import Persistence
import SyncEngine
@testable import AppFeature

/// WP-ACCOUNT-02 — the live-wiring proof for truthful account deletion.
///
/// Two things were true at base and both had to change:
///
/// - `Endpoints.deleteAccount()` posted an empty body, and the deployed route
///   (`app/app/api/book/me/account/delete/route.ts`) refuses anything whose
///   `confirm` is not `"DELETE"` with `400 confirmation_required` — so tapping
///   the delete button could only ever fail; and
/// - `UserDataWipe.wipe(userId:context:)`, documented as "the consented
///   account-erasure primitive (delete-account / explicit reset)", had ZERO
///   production callers, so a deletion that did succeed left the account's
///   downloads, outbox, notes and cached content on the device.
///
/// The erasure's own behaviour is proved in `PersistenceTests.AccountErasureTests`
/// (it drives the real ``LiveAccountErasure`` over a real account resource
/// bundle). These tests pin the remaining half: that the production composition
/// root actually builds one, and that sign-out still does not.
@Suite("Account deletion wiring")
struct AccountDeletionCompositionTests {

    @Test("the composition root gives the settings model a real erasure and notice store")
    func compositionRootWiresTheErasure() throws {
        let composition = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AppFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // AppFeature (package)
            .appending(path: "Sources/AppFeature/SessionFeatureModels.swift")
        let source = try String(contentsOf: composition, encoding: .utf8)
        let code = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
            .joined(separator: "\n")

        // Assembled at runtime so this guard cannot match its own explanation.
        let erasureCall = "accountErasure: Live" + "AccountErasure("
        let noticeCall = "lifecycleNoticeStore: UserDefaults" + "AccountLifecycleNoticeStore()"
        #expect(code.contains(erasureCall))
        #expect(code.contains(noticeCall))
        // Wired to THIS account's bundle and download manager, not a fresh one.
        #expect(code.contains("resources: graph.persistence"))
        #expect(code.contains("downloads: graph.downloadManager"))
        // And to this account's own writers, so the purge is preceded by a stop
        // that reaches the engine that would otherwise drain into it.
        let quiesceCall = "accountWorkQuiesce: Session" + "AccountWorkQuiesce("
        #expect(code.contains(quiesceCall))
        #expect(code.contains("syncEngine: graph.syncEngine"))
    }

    /// The seam is only worth wiring if it actually stops the dispatcher and
    /// waits for it. `SyncEngine.stop()` cancels the drain and the monitor,
    /// joins both, and leaves the engine refusing new triggers; `cancelAll()`
    /// stops transfers WITHOUT deactivating the manager the erasure then calls
    /// `deleteAllBookDownloads` on.
    @Test("the live quiesce stops the account's dispatcher, and a later drain does not fire")
    @MainActor
    func liveQuiesceStopsTheAccountsWriters() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "cf-quiesce-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: "account-quiesce")
        let accountID = "account-quiesce"
        let client = MockAPIClient()
        await client.setDefault(.failure(.offline))
        let engine = SyncEngine(apiClient: client, container: resources.controller.container)
        let downloads = DownloadManager(
            resources: resources,
            apiClient: client,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString))
        )
        await engine.start(userId: accountID)

        let quiesce = SessionAccountWorkQuiesce(syncEngine: engine, downloads: downloads)

        // Bounded: a quiesce that never returns is itself the failure this
        // ordering exists to prevent, so the lane fails rather than hangs.
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await quiesce.quiesceAccountWork()
                // Brief requirement 5: a drain queued for this account AFTER the
                // deletion must not fire. The row is written post-quiesce, as a
                // late writer would, and the engine is asked to drain it.
                await MainActor.run {
                    resources.controller.mainContext.insert(PendingMutation(
                        userId: accountID,
                        kindRaw: MutationKind.progressCursor.rawValue,
                        payloadJSON: "{}"
                    ))
                    try? resources.controller.mainContext.save()
                }
                await engine.drainPendingWork(userId: accountID)
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(20))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(finished, "the live quiesce did not return within 20s")

        // Nothing was posted for the account, and the row is still on the device
        // rather than dropped: quiesced is not the same as drained.
        #expect(await client.recordedEndpoints.isEmpty)
        #expect(try resources.controller.mainContext.fetchCount(
            FetchDescriptor<PendingMutation>()
        ) == 1)
        // And the manager the erasure calls next is still able to delete: a
        // `pause()` here would make `deleteAllBookDownloads` throw `.inactive`
        // and turn the quiesce into a failed download purge.
        try await downloads.deleteAllBookDownloads(userId: accountID)
    }

    @Test("sign-out keeps using the retaining wipe, not the erasure")
    func signOutStillRetainsUnsyncedWork() throws {
        let bootstrap = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/AppFeature/ConfiguredAppRootView.swift")
        let source = try String(contentsOf: bootstrap, encoding: .utf8)
        let retaining = "wipeCache" + "RetainingUnsyncedWrites"
        let erasing = "UserDataWipe.erase" + "AccountPrivateStore"
        #expect(source.contains(retaining))
        // Deleting the account is the only path that erases; signing out is not.
        #expect(!source.contains(erasing))
    }
}
