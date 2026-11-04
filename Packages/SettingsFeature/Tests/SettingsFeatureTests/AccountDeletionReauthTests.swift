import Foundation
import SwiftData
import Testing
@testable import AuthKit
import CoreKit
import Persistence
@testable import SettingsFeature

/// STEPUP (CL-092, OD-13), invariants 13 and 15; red-team K.
///
/// A deletion the deployed route refuses with `401 reauth_required`
/// (`app/app/api/book/_lib/http.ts:243-251`; the route calls
/// `requireRecentAuth(user, 10)`, `me/account/delete/route.ts:31-125`) asks the
/// reader to confirm who they are IN the delete sheet, then sends the deletion
/// exactly once more with the same confirmation body. The app's Reauth sheet
/// hangs off the tab shell and cannot present over the delete sheet, so the
/// step-up is hosted inline: the session reports `.inline` while it waits, and
/// the stage carries the form's session.
@Suite("Account deletion — confirm identity, then replay once", .timeLimit(.minutes(1)))
@MainActor
struct AccountDeletionReauthTests {
    private let accountID = "settings-reauth-account"

    /// Answers `reauth_required` to the first deletion and success afterwards,
    /// counting every request.
    private final class StaleSignInRepository: SettingsRepository, @unchecked Sendable {
        private(set) var deleteCount = 0
        func getReadingSettings() async throws -> UserReadingSettings? { nil }
        func patchReadingSettings(_ patch: UserReadingSettings) async throws {}
        func exportData() async throws -> Data { Data() }
        func deactivateAccount() async throws {}
        func deleteAccount() async throws {
            deleteCount += 1
            if deleteCount == 1 { throw AppError.reauthRequired }
        }
    }

    private struct Harness {
        let repository: StaleSignInRepository
        let erasure: SpyAccountErasure
        let session: SessionManager
        let stepUp: AccountStepUp
        let model: SettingsModel
    }

    private func makeHarness(suite: String) throws -> Harness {
        let container = try PersistenceController.makeDefault(storage: .inMemory).container
        let repository = StaleSignInRepository()
        let erasure = SpyAccountErasure(container: container)
        let identity = try #require(SessionIdentity(
            subject: accountID, username: "Reader", email: "reader@example.com", source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: StoredTokens(
                idToken: "id", accessToken: "access", refreshToken: "refresh",
                expiresAt: Date().addingTimeInterval(3_600)
            )),
            hermeticIdentity: identity
        )
        let stepUp = AccountStepUp(session: session, accountID: accountID)
        let model = SettingsModel(
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            onSignOut: {},
            accountContext: try makeDeletionAccountContext(accountID: accountID),
            accountErasure: erasure,
            lifecycleNoticeStore: SpyLifecycleNoticeStore(),
            accountStepUp: stepUp
        )
        return Harness(repository: repository, erasure: erasure, session: session, stepUp: stepUp, model: model)
    }

    @MainActor
    private final class Completion {
        var isDone = false
    }

    /// Runs `operation`, reporting when it finished, so the test waits boundedly.
    private func start(_ operation: @escaping @MainActor () async -> Void) -> Completion {
        let completion = Completion()
        Task { @MainActor in
            await operation()
            completion.isDone = true
        }
        return completion
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// Polls until the delete flow is waiting on the reader, or gives up.
    private func waitForIdentityConfirmation(_ harness: Harness) async {
        for _ in 0..<400 {
            if harness.model.deletionStage == .confirmingIdentity(harness.stepUp),
               harness.session.stepUpWaiterCount == 1 { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the delete flow never asked the reader to confirm who they are")
    }

    @Test("a confirmed step-up replays the deletion exactly once; a cancelled one replays nothing")
    func reauthThenReplayDeletesExactlyOnce() async throws {
        let confirmed = try makeHarness(suite: "test.settings.delete.reauth.confirmed.\(UUID().uuidString)")
        let deletion = start { await confirmed.model.confirmDelete() }
        await waitForIdentityConfirmation(confirmed)
        // Hosted in the delete sheet: the app's Reauth sheet is not presented.
        #expect(confirmed.session.stepUpPresentation == .inline)

        confirmed.session.stepUpCompleted()
        try #require(await eventually { deletion.isDone }, "the deletion never finished")

        #expect(confirmed.repository.deleteCount == 2)
        #expect(confirmed.erasure.erasedAccountIDs == [accountID], "the purge runs once")
        guard case .deleted = confirmed.model.deletionStage else {
            Issue.record("expected .deleted, got \(confirmed.model.deletionStage)")
            return
        }

        let cancelled = try makeHarness(suite: "test.settings.delete.reauth.cancelled.\(UUID().uuidString)")
        let blocked = start { await cancelled.model.confirmDelete() }
        await waitForIdentityConfirmation(cancelled)
        cancelled.session.cancelStepUp()
        try #require(await eventually { blocked.isDone }, "a cancelled confirmation must end the flow")

        #expect(cancelled.repository.deleteCount == 1)
        #expect(cancelled.erasure.erasedAccountIDs.isEmpty)
        #expect(cancelled.model.deletionStage == .blocked(.needsFreshSignIn))
        #expect(!AccountDeletionBlock.needsFreshSignIn.message.contains("Sign out, sign in"))
        #expect(cancelled.session.authState == .signedIn(try #require(cancelled.session.currentIdentity)),
                "cancelling the confirmation keeps the reader signed in")
    }

    @Test("without a step-up wired, a stale sign-in blocks after one request, as before")
    func unwiredStepUpStillBlocks() async throws {
        let repository = StaleSignInRepository()
        let model = SettingsModel(
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.delete.reauth.unwired")),
            onSignOut: {},
            accountContext: try makeDeletionAccountContext(accountID: accountID)
        )
        await model.confirmDelete()
        #expect(repository.deleteCount == 1)
        #expect(model.deletionStage == .blocked(.needsFreshSignIn))
    }
}
