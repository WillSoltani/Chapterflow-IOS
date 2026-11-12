import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import SettingsFeature

/// W5-SIGNIN-ACCOUNT stage 4, the Settings half: what the delete sheet may say
/// about downloads it could not read (V1-06), what settles a purge debt when
/// the erasure keeps staged captures by policy (CAPTURE-RESIDUE, CL-029), and
/// which teardown a confirmed deactivation runs (DEACTIVATE, CL-028).
@Suite("Account lifecycle — measured disclosure, residue, deactivation")
@MainActor
struct AccountLifecycleEndTests {

    // MARK: - V1-06

    @Test("an unreadable download inventory is disclosed as unknown, never as no downloads")
    func unreadableInventoryIsDisclosedAsUnknown() async throws {
        let model = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.v106.unread")),
            onSignOut: {},
            downloadInfoProvider: InventoryDownloads(reading: .unavailable),
            accountContext: try makeDeletionAccountContext()
        )

        await model.prepareDeletion()

        let disclosure = try #require(model.deletionDisclosure)
        #expect(disclosure.downloadedBookCount == nil)
        #expect(disclosure.downloadedBytes == nil)
    }

    @Test("a measured inventory is disclosed as measured")
    func measuredInventoryIsDisclosed() async throws {
        let book = DownloadedBookInfo(bookId: "b1", title: "Deep Work", totalBytes: 4_096, downloadedAt: nil)
        let model = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.v106.measured")),
            onSignOut: {},
            downloadInfoProvider: InventoryDownloads(reading: .measured([book])),
            accountContext: try makeDeletionAccountContext()
        )

        await model.prepareDeletion()

        let disclosure = try #require(model.deletionDisclosure)
        #expect(disclosure.downloadedBookCount == 1)
        #expect(disclosure.downloadedBytes == 4_096)
    }

    // MARK: - CAPTURE-RESIDUE trap

    @Test("captures kept by policy are disclosed, and never keep the purge debt owed")
    func residueIsDisclosedAndSettlesTheDebt() async throws {
        let debts = SpyPurgeDebtStore()
        let notices = SpyLifecycleNoticeStore()
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: ResidueErasure(residue: 2),
            notices: notices,
            suite: "test.settings.residue",
            debts: debts
        )

        await model.confirmDelete()

        // Every owned store was measured gone: the debt is settled, so the next
        // launch does not purge (and drop the Spotlight index) again for rows
        // the policy will never take.
        #expect(debts.recorded.count == 1)
        #expect(debts.pending() == nil)
        // The device is not called clear: two captures that might be this
        // account's are still staged.
        #expect(notices.recorded == [.deletedWithDataRemaining])
        guard case .deleted(let receipt) = model.deletionStage else {
            Issue.record("expected the deleted stage, got \(model.deletionStage)")
            return
        }
        #expect(receipt.unattributedCaptureResidue == 2)
        #expect(!receipt.isComplete)
    }

    @Test("an unread residue is never a complete deletion")
    func unreadResidueIsNotComplete() async throws {
        let debts = SpyPurgeDebtStore()
        let notices = SpyLifecycleNoticeStore()
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: ResidueErasure(residue: nil),
            notices: notices,
            suite: "test.settings.residue.unread",
            debts: debts
        )

        await model.confirmDelete()

        #expect(debts.pending() == nil)
        #expect(notices.recorded == [.deletedWithDataRemaining])
    }

    // MARK: - DEACTIVATE

    @Test("a confirmed deactivation runs the deactivation teardown, not the ordinary sign-out")
    func confirmedDeactivationRunsItsOwnTeardown() async throws {
        var ran: [String] = []
        let notices = SpyLifecycleNoticeStore()
        let model = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.deactivate.hook")),
            onSignOut: { ran.append("signOut") },
            accountContext: try makeDeletionAccountContext(),
            lifecycleNoticeStore: notices,
            onAccountDeactivated: { ran.append("deactivated") }
        )

        await model.confirmDeactivate()

        #expect(ran == ["deactivated"])
        #expect(notices.recorded == [.deactivated])
    }

    @Test("a deactivation the server refused runs no teardown and records nothing")
    func refusedDeactivationRunsNothing() async throws {
        var ran: [String] = []
        let notices = SpyLifecycleNoticeStore()
        let repository = FakeSettingsRepository()
        repository.shouldFail = true
        let model = SettingsModel(
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.deactivate.refused")),
            onSignOut: { ran.append("signOut") },
            accountContext: try makeDeletionAccountContext(),
            lifecycleNoticeStore: notices,
            onAccountDeactivated: { ran.append("deactivated") }
        )

        await model.confirmDeactivate()

        #expect(ran.isEmpty)
        #expect(notices.recorded.isEmpty)
    }
}

// MARK: - Doubles

/// Measured or unreadable, as the test says. Its legacy reads collapse to empty
/// and zero, as `DownloadManager`'s do for an unreadable inventory.
private final class InventoryDownloads: DownloadInfoProviding, @unchecked Sendable {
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

/// Erases every store the account owns and reports the staged-capture residue
/// the test names.
@MainActor
private final class ResidueErasure: AccountErasing {
    private let residue: Int?
    init(residue: Int?) { self.residue = residue }
    func unsyncedWriteCount(accountID: String) -> Int? { 0 }
    func eraseAccountData(accountID: String) async -> AccountErasureReceipt {
        AccountErasureReceipt(
            erased: AccountLocalStore.allCases,
            failed: [],
            unattributedCaptureResidue: residue
        )
    }
}
