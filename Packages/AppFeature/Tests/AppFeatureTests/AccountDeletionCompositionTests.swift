import Foundation
import Testing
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
