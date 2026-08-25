import Testing
import Foundation
import SwiftData
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence
import Networking

// Fixtures for the account-lifecycle suites in `AccountDeletionTests.swift`,
// held here so neither file grows past the 600-line limit.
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

/// The order the deletion flow did things in, as the flow itself reports them.
@MainActor
final class DeletionActionLog {
    private(set) var actions: [String] = []
    func record(_ action: String) { actions.append(action) }
}

/// A drain already in flight when the deletion is confirmed.
///
/// It lands its acknowledgement row when released — `CachedKeyValue` under
/// ``MutationOutcomeLedger/accountPrefix(userId:)``, exactly what the real
/// engine writes. The question this fixture asks is whether anything released
/// and joined it BEFORE the purge; whatever lands after is retained by the
/// sign-out wipe and outlives the account it belonged to.
@MainActor
final class InFlightDrainSimulator {
    private let container: ModelContainer
    private let accountID: String
    private var landed = false

    init(container: ModelContainer, accountID: String) {
        self.container = container
        self.accountID = accountID
    }

    /// Releases the pass and waits for it, as `SyncEngine.stop()` does.
    func releaseAndJoin() {
        guard !landed else { return }
        landed = true
        let key = "\(MutationOutcomeLedger.accountPrefix(userId: accountID))progressCursor.m1"
        container.mainContext.insert(CachedKeyValue(key: key, value: "{\"state\":\"acknowledged\"}"))
        try? container.mainContext.save()
    }
}

/// Stands in for the composition root's live quiesce: releases and joins the
/// in-flight drain, and records that it ran.
@MainActor
final class SpyAccountWorkQuiesce: AccountWorkQuiescing {
    private let log: DeletionActionLog?
    private let drain: InFlightDrainSimulator?
    private(set) var quiesceCount = 0

    init(log: DeletionActionLog? = nil, drain: InFlightDrainSimulator? = nil) {
        self.log = log
        self.drain = drain
    }

    func quiesceAccountWork() async {
        quiesceCount += 1
        log?.record("quiesce")
        drain?.releaseAndJoin()
    }
}

/// Erases through the real ``UserDataWipe`` account primitive over a shared
/// in-memory store, and records what it was asked to erase.
@MainActor
final class SpyAccountErasure: AccountErasing {
    let container: ModelContainer
    var unsyncedCount: Int?
    private(set) var erasedAccountIDs: [String] = []
    private let failedStores: [AccountLocalStore]

    /// A drain that was in flight when the deletion was confirmed. The erasure
    /// releases it AFTER the wipe: whatever nothing joined beforehand lands on a
    /// device the flow has already reported cleared.
    private let landingDrain: InFlightDrainSimulator?
    private let log: DeletionActionLog?

    init(
        container: ModelContainer,
        unsyncedCount: Int? = 0,
        failedStores: [AccountLocalStore] = [],
        landingDrain: InFlightDrainSimulator? = nil,
        log: DeletionActionLog? = nil
    ) {
        self.container = container
        self.unsyncedCount = unsyncedCount
        self.failedStores = failedStores
        self.landingDrain = landingDrain
        self.log = log
    }

    func unsyncedWriteCount(accountID: String) -> Int? { unsyncedCount }

    func eraseAccountData(accountID: String) async -> AccountErasureReceipt {
        erasedAccountIDs.append(accountID)
        log?.record("erase")
        try? UserDataWipe.wipe(userId: accountID, context: container.mainContext)
        landingDrain?.releaseAndJoin()
        return AccountErasureReceipt(
            erased: AccountLocalStore.allCases.filter { !failedStores.contains($0) },
            failed: failedStores
        )
    }
}

/// Records the debt a confirmed deletion owes, in the order the flow writes it,
/// so a test can prove the debt existed BEFORE the purge rather than after it.
@MainActor
final class SpyPurgeDebtStore: AccountPurgeDebtStoring {
    private(set) var recorded: [AccountPurgeDebt] = []
    private(set) var settleCount = 0
    private var debt: AccountPurgeDebt?
    private let log: DeletionActionLog?

    init(log: DeletionActionLog? = nil) {
        self.log = log
    }

    func record(_ debt: AccountPurgeDebt) {
        recorded.append(debt)
        self.debt = debt
        log?.record("owe")
    }

    func pending() -> AccountPurgeDebt? { debt }

    func settle() {
        settleCount += 1
        debt = nil
        log?.record("settle")
    }
}

@MainActor
final class SpyLifecycleNoticeStore: AccountLifecycleNoticeStoring {
    private(set) var recorded: [AccountLifecycleNotice] = []
    func record(_ notice: AccountLifecycleNotice) { recorded.append(notice) }
    func takePending() -> AccountLifecycleNotice? { recorded.last }
}

@MainActor
func seedAccountRows(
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
func rowCount(_ context: ModelContext, accountID: String) throws -> (Int, Int) {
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
func makeModel(
    repository: any SettingsRepository,
    accountID: String,
    erasure: (any AccountErasing)?,
    notices: any AccountLifecycleNoticeStoring,
    suite: String,
    quiesce: any AccountWorkQuiescing = NoopAccountWorkQuiescing(),
    permit: SessionWorkPermit = SessionWorkPermit(),
    debts: any AccountPurgeDebtStoring = NoopAccountPurgeDebtStore(),
    onSignOut: @escaping () async -> Void = {},
    onAccountDeleted: (() async -> Void)? = nil
) throws -> SettingsModel {
    SettingsModel(
        repository: repository,
        preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
        onSignOut: onSignOut,
        accountContext: try makeDeletionAccountContext(accountID: accountID),
        workPermit: permit,
        accountErasure: erasure,
        lifecycleNoticeStore: notices,
        accountWorkQuiesce: quiesce,
        purgeDebtStore: debts,
        onAccountDeleted: onAccountDeleted
    )
}

// MARK: - Repositories that answer the way the network really can

/// A repository whose account-lifecycle call runs a side effect once the SERVER
/// HAS COMMITTED, before the call returns — the shape of a sign-out (a second
/// tap, or a forced sign-out from a token failure) racing an in-flight POST.
final class RacingSignOutRepository: SettingsRepository, @unchecked Sendable {
    // concurrency-invariant: `permit` is a `Sendable` lock-backed gate set once
    // at construction and only read here.
    private let permit: SessionWorkPermit

    init(quiescing permit: SessionWorkPermit) {
        self.permit = permit
    }

    func getReadingSettings() async throws -> UserReadingSettings? { nil }
    func patchReadingSettings(_ patch: UserReadingSettings) async throws {}
    func exportData() async throws -> Data { Data() }

    func deactivateAccount() async throws { permit.quiesce() }
    func deleteAccount() async throws { permit.quiesce() }
}

/// A repository whose account-lifecycle call is abandoned in flight: the request
/// never produced an answer, so whether the server committed is UNKNOWN.
final class InterruptedRepository: SettingsRepository, @unchecked Sendable {
    func getReadingSettings() async throws -> UserReadingSettings? { nil }
    func patchReadingSettings(_ patch: UserReadingSettings) async throws {}
    func exportData() async throws -> Data { Data() }

    func deactivateAccount() async throws { throw CancellationError() }
    func deleteAccount() async throws { throw CancellationError() }
}
