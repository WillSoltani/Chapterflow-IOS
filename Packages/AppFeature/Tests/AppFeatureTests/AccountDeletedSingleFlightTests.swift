@testable import AuthKit
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// REMOTE-DELETE (CL-026), invariant 21, red-team S: repeat `account_deleted`
// signals during one teardown start nothing.
//
// `AccountEndTeardownTests.accountDeletedEndsSessionOnceRecordsDebtAndHonestNotice`
// drives five concurrent 403s through the production request stack. Whether a
// repeat signal reaches the main actor before or after the teardown task it
// started begins running is the scheduler's choice there, so that test cannot
// pin the coordinator's single-flight flag on its own: before the task runs,
// that flag is the only thing that stops a repeat. Here the five signals land
// back to back on the main actor, before the task can run, so every run decides
// the same way.

@MainActor
private final class RecordedNotices: AccountLifecycleNoticeStoring {
    private(set) var recorded: [AccountLifecycleNotice] = []
    func record(_ notice: AccountLifecycleNotice) { recorded.append(notice) }
    func takePending() -> AccountLifecycleNotice? { recorded.last }
}

@MainActor
private final class CountedDebts: AccountPurgeDebtStoring {
    private(set) var recordCount = 0
    private var debt: AccountPurgeDebt?
    func record(_ debt: AccountPurgeDebt) {
        recordCount += 1
        self.debt = debt
    }
    func pending() -> AccountPurgeDebt? { debt }
    func settle() { debt = nil }
}

@MainActor
private final class Tally {
    private(set) var value = 0
    func bump() { value += 1 }
}

@Suite("Account end — one teardown for repeat deletion signals")
@MainActor
struct AccountDeletedSingleFlightTests {
    private let accountID = "single-flight-a"

    @Test("five account_deleted signals that land before the teardown starts end the session once")
    func repeatSignalsBeforeTheTeardownStartsEndTheSessionOnce() async throws {
        let identity = try #require(SessionIdentity(
            subject: accountID, username: "Reader", email: nil, source: .cognitoUserPool
        ))
        let tokens = InMemoryTokenStore(tokens: makeStackTokens(subject: accountID, marker: "a"))
        let signOuts = Tally()
        // The provider's local sign-out fails: the deleted account is still
        // never handed back.
        let session = SessionManager(
            tokenStore: tokens, hermeticIdentity: identity,
            hermeticSignOut: { signOuts.bump(); return false }
        )
        let debts = CountedDebts()
        let notices = RecordedNotices()
        let resumes = Tally()
        let invalidations = Tally()
        let spotlightRemovals = Tally()
        let validated = makeTestValidatedConfig()
        let model = AppModel(
            config: validated,
            persistence: try makeTestPersistenceResources(),
            authService: AuthService(config: validated.value),
            session: session,
            accountPersistenceLoader: InMemoryAccountPersistenceLoader(
                root: FileManager.default.temporaryDirectory.appending(path: "cf-singleflight-\(UUID().uuidString)")
            ),
            scopeBuilder: { context in
                SessionScope(context: context, permit: SessionWorkPermit(), operations: SessionScopeOperations(
                    activate: {}, quiesce: {}, resume: { resumes.bump() }, invalidate: { invalidations.bump() }
                ))
            },
            sessionFeatureModelsBuilder: makeTestSessionFeatureModels,
            owedPurge: LiveAccountPurgeDebtSettlement(debts: debts),
            captureIdentity: SharedCaptureIdentityStore(suiteName: "cf-singleflight-capture-\(UUID().uuidString)"),
            lifecycleNotices: notices,
            spotlightRemoval: { spotlightRemovals.bump() }
        )
        await model.reconcileCurrentSession()
        try #require(model.activeSessionScope != nil)

        for _ in 0..<5 { session.accountDeletedByServer(forAccountID: accountID) }

        #expect(debts.recordCount == 1, "only the first signal may record the debt")
        #expect(notices.recorded == [.deletedOnServer])
        // The pin above is synchronous. The teardown's end is waited for with
        // a wider bound than `stackEventually`'s five seconds: a filtered run
        // on this host once took longer than that to reach `.signedOut`.
        #expect(await teardownEnded {
            session.authState == .signedOut && model.activeSessionScope == nil && model.sessionScopePhase == .none
        })
        #expect(debts.recordCount == 1)
        #expect(notices.recorded == [.deletedOnServer])
        #expect(signOuts.value == 1, "one teardown")
        #expect(invalidations.value == 1)
        #expect(resumes.value == 0)
        #expect(try tokens.load() == nil)
        // The closed account's Spotlight index is removed once, through the
        // coordinator's removal seam: the teardown never waits on the
        // system's Core Spotlight reply in a host test.
        #expect(spotlightRemovals.value == 1)
    }
}
