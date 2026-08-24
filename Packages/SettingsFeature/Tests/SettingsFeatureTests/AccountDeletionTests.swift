import Testing
import Foundation
import SwiftData
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence
import Networking

// MARK: - Server-first ordering

@Suite("Account deletion — server first, then local")
struct AccountDeletionOrderingTests {

    @Test("a confirmed deletion erases this account's local work, then signs out")
    @MainActor
    func confirmedDeletionErasesLocalWork() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let context = container.mainContext
        let accountID = "settings-test-account"
        try seedAccountRows(context, accountID: accountID)

        let erasure = SpyAccountErasure(container: container)
        let notices = SpyLifecycleNoticeStore()
        var signedOut = false
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: accountID,
            erasure: erasure,
            notices: notices,
            suite: "test.settings.delete.confirmed",
            onSignOut: { signedOut = true }
        )

        await model.confirmDelete()

        let (outbox, books) = try rowCount(context, accountID: accountID)
        #expect(outbox == 0)
        #expect(books == 0)
        #expect(erasure.erasedAccountIDs == [accountID])
        #expect(notices.recorded == [.deleted])
        #expect(signedOut)
        #expect(model.deletionStage == .deleted(
            AccountErasureReceipt(erased: AccountLocalStore.allCases, failed: [])
        ))
    }

    @Test("a drain in flight at confirmation is stopped before anything is purged")
    @MainActor
    func inFlightDrainIsJoinedBeforeThePurge() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let accountID = "settings-test-account"
        let log = DeletionActionLog()
        let drain = InFlightDrainSimulator(container: container, accountID: accountID)
        let quiesce = SpyAccountWorkQuiesce(log: log, drain: drain)
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: accountID,
            erasure: SpyAccountErasure(container: container, landingDrain: drain, log: log),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.quiesce",
            quiesce: quiesce
        )

        await model.confirmDelete()

        #expect(quiesce.quiesceCount == 1)
        #expect(log.actions == ["quiesce", "erase"])
        // A drain's acknowledgement rows are `CachedKeyValue` under the account's
        // outcome prefix, and the sign-out wipe RETAINS exactly those: anything
        // landing after the purge stays on the device for an account that no
        // longer exists, after the app said the device was cleared.
        let prefix = MutationOutcomeLedger.accountPrefix(userId: accountID)
        let rows = try container.mainContext.fetch(FetchDescriptor<CachedKeyValue>())
            .filter { $0.key.hasPrefix(prefix) }
        #expect(rows.isEmpty, "a drain landed \(rows.count) row(s) after the device was reported cleared")
    }

    @Test("a blocked deletion stops no background work — the account is still live")
    @MainActor
    func blockedDeletionDoesNotQuiesce() async throws {
        let repo = FakeSettingsRepository()
        repo.failure = .reauthRequired
        let quiesce = SpyAccountWorkQuiesce()
        let model = try makeModel(
            repository: repo,
            accountID: "settings-test-account",
            erasure: nil,
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.noquiesce",
            quiesce: quiesce
        )
        await model.confirmDelete()
        #expect(model.deletionStage == .blocked(.needsFreshSignIn))
        #expect(quiesce.quiesceCount == 0)
    }

    @Test("an incomplete purge reaches the signed-out surface as an incomplete purge")
    @MainActor
    func partialPurgeSurvivesTheSignOutBoundary() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let notices = SpyLifecycleNoticeStore()
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container, failedStores: [.downloads]),
            notices: notices,
            suite: "test.settings.delete.partialnotice"
        )

        await model.confirmDelete()

        // The sheet's own copy is torn down by the sign-out a frame later; the
        // banner on the entry surface is what the user reads.
        #expect(notices.recorded == [.deletedWithDataRemaining])
        let notice = try #require(notices.recorded.first)
        #expect(notice.message.contains("could not be removed"))
        #expect(notice.message == model.deletionStage.completionMessage)
    }

    @Test("a complete purge is confirmed as complete, and says so once")
    @MainActor
    func completePurgeIsConfirmedCleanly() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let notices = SpyLifecycleNoticeStore()
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container),
            notices: notices,
            suite: "test.settings.delete.completenotice"
        )
        await model.confirmDelete()
        #expect(notices.recorded == [.deleted])
        let notice = try #require(notices.recorded.first)
        #expect(!notice.message.contains("could not be removed"))
        #expect(notice.message == model.deletionStage.completionMessage)
    }

    @Test("deleting one account never touches another account's rows")
    @MainActor
    func deletionIsIsolatedFromOtherAccounts() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let context = container.mainContext
        try seedAccountRows(context, accountID: "settings-test-account")
        try seedAccountRows(context, accountID: "other-account-b")

        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.isolation"
        )
        await model.confirmDelete()

        #expect(try rowCount(context, accountID: "settings-test-account") == (0, 0))
        #expect(try rowCount(context, accountID: "other-account-b") == (1, 1))
    }

    @Test("a stale sign-in blocks the deletion and purges nothing")
    @MainActor
    func staleSignInFailsClosed() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let context = container.mainContext
        let accountID = "settings-test-account"
        try seedAccountRows(context, accountID: accountID)

        let repo = FakeSettingsRepository()
        repo.failure = .reauthRequired
        let erasure = SpyAccountErasure(container: container)
        let notices = SpyLifecycleNoticeStore()
        var signedOut = false
        let model = try makeModel(
            repository: repo,
            accountID: accountID,
            erasure: erasure,
            notices: notices,
            suite: "test.settings.delete.reauth",
            onSignOut: { signedOut = true }
        )

        await model.confirmDelete()

        #expect(model.deletionStage == .blocked(.needsFreshSignIn))
        #expect(model.error?.code == "reauth_required")
        // Nothing removed, still signed in, nothing claimed.
        #expect(try rowCount(context, accountID: accountID) == (1, 1))
        #expect(erasure.erasedAccountIDs.isEmpty)
        #expect(notices.recorded.isEmpty)
        #expect(!signedOut)
        #expect(model.deletionStage.completionMessage == nil)
        if case .blocked(let block) = model.deletionStage {
            #expect(!block.isRetryable)
        }
    }

    @Test("an unreachable server blocks the deletion and offers a retry")
    @MainActor
    func unreachableServerFailsClosed() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let context = container.mainContext
        let accountID = "settings-test-account"
        try seedAccountRows(context, accountID: accountID)

        let repo = FakeSettingsRepository()
        repo.failure = .offline
        let erasure = SpyAccountErasure(container: container)
        var signedOut = false
        let model = try makeModel(
            repository: repo,
            accountID: accountID,
            erasure: erasure,
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.offline",
            onSignOut: { signedOut = true }
        )

        await model.confirmDelete()

        #expect(model.deletionStage == .blocked(.unconfirmed(.offline)))
        #expect(try rowCount(context, accountID: accountID) == (1, 1))
        #expect(erasure.erasedAccountIDs.isEmpty)
        #expect(!signedOut)
        if case .blocked(let block) = model.deletionStage {
            #expect(block.isRetryable)
            #expect(block.message.contains("nothing on this device was removed"))
        }
    }

    @Test("a server refusal is not reported as a deletion")
    @MainActor
    func serverRefusalIsNotADeletion() async throws {
        let repo = FakeSettingsRepository()
        repo.failure = .server(
            code: "confirmation_required", message: "Request body must include confirm.", requestId: nil
        )
        let model = try makeModel(
            repository: repo,
            accountID: "settings-test-account",
            erasure: nil,
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.refused"
        )
        await model.confirmDelete()
        #expect(model.deletionStage.completionMessage == nil)
        if case .blocked(let block) = model.deletionStage {
            #expect(block == .refused(.server(code: "confirmation_required", message: "", requestId: nil)))
        } else {
            Issue.record("Expected a blocked stage, got \(model.deletionStage)")
        }
    }

    @Test("without a wired erasure the flow never claims a cleared device")
    @MainActor
    func missingErasureIsNotAClearedDevice() async throws {
        let notices = SpyLifecycleNoticeStore()
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: nil,
            notices: notices,
            suite: "test.settings.delete.noeraser"
        )
        await model.confirmDelete()

        guard case .deleted(let receipt) = model.deletionStage else {
            Issue.record("Expected a confirmed deletion, got \(model.deletionStage)")
            return
        }
        #expect(!receipt.isComplete)
        #expect(Set(receipt.failed) == Set(AccountLocalStore.allCases))
        #expect(receipt.erased.isEmpty)
        let message = try #require(model.deletionStage.completionMessage)
        #expect(message.contains("could not be removed"))
        // The account IS gone server-side, so a notice is still owed — but the
        // one that survives to the entry surface must say what was measured,
        // not the clean confirmation this receipt does not support.
        #expect(notices.recorded == [.deletedWithDataRemaining])
        #expect(notices.recorded.first?.message == message)
    }
}

// MARK: - Disclosure

@Suite("Account deletion — informed consent")
struct AccountDeletionDisclosureTests {

    @Test("the disclosure reports the measured unsynced count")
    @MainActor
    func disclosesUnsyncedWork() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container, unsyncedCount: 4),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.disclose"
        )
        await model.prepareDeletion()
        let disclosure = try #require(model.deletionDisclosure)
        #expect(disclosure.unsyncedWriteCount == 4)
        #expect(disclosure.hasUnsyncedWork)
        #expect(!disclosure.unsyncedWorkIsUnknown)
    }

    @Test("an unreadable outbox is disclosed as unknown, never as none")
    @MainActor
    func unknownUnsyncedWorkIsNotZero() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container, unsyncedCount: nil),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.unknown"
        )
        await model.prepareDeletion()
        let disclosure = try #require(model.deletionDisclosure)
        #expect(disclosure.unsyncedWriteCount == nil)
        #expect(disclosure.unsyncedWorkIsUnknown)
        #expect(!disclosure.hasUnsyncedWork)
    }

    /// The disclosure is the whole reason requirement 2 exists, and it was
    /// rendering `^[3 change](inflect: true) …` at the reader: the lines were
    /// `String`s handed to `Text`, which picks `Text.init<S: StringProtocol>`
    /// and prints them verbatim.
    @Test("the device disclosure reads as sentences, not as inflection markup")
    @MainActor
    func disclosureLinesResolveTheirMarkup() {
        let plural = AccountDeletionDisclosure(
            unsyncedWriteCount: 3, downloadedBookCount: 2, downloadedBytes: 148_000_000
        ).deviceDisclosureLines.map { String($0.characters) }
        for line in plural {
            #expect(!line.contains("^["), "markup reached the reader verbatim: \(line)")
            #expect(!line.contains("inflect:"), "markup reached the reader verbatim: \(line)")
        }
        #expect(plural.contains { $0.contains("3 unsynced changes") })
        #expect(plural.contains { $0.contains("2 downloaded books") })

        let singular = AccountDeletionDisclosure(
            unsyncedWriteCount: 1, downloadedBookCount: 1, downloadedBytes: 1_000_000
        ).deviceDisclosureLines.map { String($0.characters) }
        #expect(singular.contains { $0.contains("1 unsynced change ") })
        #expect(singular.contains { $0.contains("1 downloaded book ") })
    }

    @Test("what the device could not measure is disclosed as unchecked, never as none")
    @MainActor
    func unknownDisclosureLinesSaySo() {
        let unknown = AccountDeletionDisclosure(
            unsyncedWriteCount: nil, downloadedBookCount: nil, downloadedBytes: nil
        ).deviceDisclosureLines.map { String($0.characters) }
        #expect(unknown.count == 2)
        #expect(unknown.allSatisfy { $0.contains("could not check") })
        #expect(!unknown.contains { $0.contains("0 ") })

        let none = AccountDeletionDisclosure(
            unsyncedWriteCount: 0, downloadedBookCount: 0, downloadedBytes: 0
        ).deviceDisclosureLines.map { String($0.characters) }
        #expect(none.contains { $0.contains("has synced") })
        #expect(none.contains { $0.contains("No books are downloaded") })
    }

    @Test("with no download provider the downloads are unknown, not zero")
    @MainActor
    func unknownDownloadsAreNotZero() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: "settings-test-account",
            erasure: SpyAccountErasure(container: container),
            notices: SpyLifecycleNoticeStore(),
            suite: "test.settings.delete.nodownloads"
        )
        await model.prepareDeletion()
        let disclosure = try #require(model.deletionDisclosure)
        #expect(disclosure.downloadedBookCount == nil)
        #expect(disclosure.downloadedBytes == nil)
    }
}

// MARK: - Deactivate

@Suite("Account deactivation")
struct AccountDeactivationTests {

    @Test("deactivating is reversible and therefore erases nothing locally")
    @MainActor
    func deactivateRetainsLocalWork() async throws {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let context = container.mainContext
        let accountID = "settings-test-account"
        try seedAccountRows(context, accountID: accountID)

        let erasure = SpyAccountErasure(container: container)
        let notices = SpyLifecycleNoticeStore()
        var signedOut = false
        let model = try makeModel(
            repository: FakeSettingsRepository(),
            accountID: accountID,
            erasure: erasure,
            notices: notices,
            suite: "test.settings.deactivate.retain",
            onSignOut: { signedOut = true }
        )

        await model.confirmDeactivate()

        #expect(signedOut)
        #expect(notices.recorded == [.deactivated])
        // The account comes back on the next sign-in, so its work stays.
        #expect(erasure.erasedAccountIDs.isEmpty)
        #expect(try rowCount(context, accountID: accountID) == (1, 1))
    }

    @Test("a failed deactivation does not sign the user out or record a notice")
    @MainActor
    func failedDeactivateStaysSignedIn() async throws {
        let repo = FakeSettingsRepository()
        repo.failure = .offline
        let notices = SpyLifecycleNoticeStore()
        var signedOut = false
        let model = try makeModel(
            repository: repo,
            accountID: "settings-test-account",
            erasure: nil,
            notices: notices,
            suite: "test.settings.deactivate.fail",
            onSignOut: { signedOut = true }
        )
        await model.confirmDeactivate()
        #expect(!signedOut)
        #expect(notices.recorded.isEmpty)
        #expect(model.error?.code == "offline")
    }
}

// MARK: - Wire contract

@Suite("Account lifecycle wire contract")
struct AccountLifecycleWireContractTests {

    @Test("a 2xx that does not confirm is not a confirmation")
    @MainActor
    func unconfirmedSuccessThrows() async throws {
        let client = MockAPIClient()
        try await client.setStub(
            UnconfirmedBody(success: false), for: "/book/me/account/delete"
        )
        let repository = LiveSettingsRepository(client: client)
        await #expect(throws: (any Error).self) {
            try await repository.deleteAccount()
        }
    }

    @Test("a confirmed answer returns normally")
    @MainActor
    func confirmedSuccessReturns() async throws {
        let client = MockAPIClient()
        try await client.setStub(
            UnconfirmedBody(success: true), for: "/book/me/account/delete"
        )
        let repository = LiveSettingsRepository(client: client)
        try await repository.deleteAccount()
    }

    @Test("the erasure's analytics-consent key matches the store that writes it")
    func analyticsConsentKeyIsPinned() {
        let namespace = "account-v1-abc123"
        let defaults = UserDefaults(suiteName: "test.settings.consentkey")
        let store = UserDefaultsAnalyticsConsentStore(defaults: defaults ?? .standard)
        store.setConsent(.granted, forAccount: namespace)
        let erasureKey = AccountErasureRegistry.analyticsConsentKey(namespace: namespace)
        #expect(defaults?.string(forKey: erasureKey) != nil)
        defaults?.removeObject(forKey: erasureKey)
    }
}

private struct UnconfirmedBody: Encodable, Sendable {
    let success: Bool
}
