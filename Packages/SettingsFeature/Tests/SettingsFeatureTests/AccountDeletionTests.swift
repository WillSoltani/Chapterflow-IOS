import Testing
import Foundation
import SwiftData
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence
import Networking

// MARK: - Fixtures

func makeDeletionAccountContext(
    accountID: String = "settings-test-account"
) throws -> AccountContext {
    let identity = try #require(SessionIdentity(
        subject: accountID,
        username: "settings-test-reader",
        email: "settings-reader@example.test",
        source: .hermeticUITest
    ))
    let config = AppConfig(
        apiBaseURL: "https://api.chapterflow.test",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_ChapterFlowTests",
        cognitoClientID: "ChapterFlowSettingsTests1234567890",
        cognitoDomain: "chapterflow-tests.auth.us-east-1.amazoncognito.com"
    )
    guard case let .valid(validatedConfig) = config.validate() else {
        Issue.record("Expected the static SettingsFeature test configuration to be valid")
        throw AccountDeletionTestSetupError.invalidConfiguration
    }
    return AccountContext(identity: identity, config: validatedConfig)
}

enum AccountDeletionTestSetupError: Error {
    case invalidConfiguration
}

/// Erases through the real ``UserDataWipe`` account primitive over a shared
/// in-memory store, and records what it was asked to erase.
@MainActor
final class SpyAccountErasure: AccountErasing {
    let container: ModelContainer
    var unsyncedCount: Int?
    private(set) var erasedAccountIDs: [String] = []
    private let failedStores: [AccountLocalStore]

    init(
        container: ModelContainer,
        unsyncedCount: Int? = 0,
        failedStores: [AccountLocalStore] = []
    ) {
        self.container = container
        self.unsyncedCount = unsyncedCount
        self.failedStores = failedStores
    }

    func unsyncedWriteCount(accountID: String) -> Int? { unsyncedCount }

    func eraseAccountData(accountID: String) async -> AccountErasureReceipt {
        erasedAccountIDs.append(accountID)
        try? UserDataWipe.wipe(userId: accountID, context: container.mainContext)
        return AccountErasureReceipt(
            erased: AccountLocalStore.allCases.filter { !failedStores.contains($0) },
            failed: failedStores
        )
    }
}

@MainActor
final class SpyLifecycleNoticeStore: AccountLifecycleNoticeStoring {
    private(set) var recorded: [AccountLifecycleNotice] = []
    func record(_ notice: AccountLifecycleNotice) { recorded.append(notice) }
    func takePending() -> AccountLifecycleNotice? { recorded.last }
}

@MainActor
private func seedAccountRows(
    _ context: ModelContext,
    accountID: String
) throws {
    context.insert(PendingMutation(
        userId: accountID,
        kindRaw: MutationKind.progressCursor.rawValue,
        payloadJSON: "{}"
    ))
    context.insert(CachedBook(
        rowId: "\(accountID):b1", userId: accountID, bookId: "b1", dataJSON: "{}"
    ))
    try context.save()
}

@MainActor
private func rowCount(_ context: ModelContext, accountID: String) throws -> (Int, Int) {
    let uid = accountID
    let outbox = try context.fetchCount(FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.userId == uid }
    ))
    let books = try context.fetchCount(FetchDescriptor<CachedBook>(
        predicate: #Predicate { $0.userId == uid }
    ))
    return (outbox, books)
}

@MainActor
private func makeModel(
    repository: FakeSettingsRepository,
    accountID: String,
    erasure: (any AccountErasing)?,
    notices: any AccountLifecycleNoticeStoring,
    suite: String,
    onSignOut: @escaping () async -> Void = {}
) throws -> SettingsModel {
    SettingsModel(
        repository: repository,
        preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
        onSignOut: onSignOut,
        accountContext: try makeDeletionAccountContext(accountID: accountID),
        accountErasure: erasure,
        lifecycleNoticeStore: notices
    )
}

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
        // The account IS gone server-side, so the notice is still the truth.
        #expect(notices.recorded == [.deleted])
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
