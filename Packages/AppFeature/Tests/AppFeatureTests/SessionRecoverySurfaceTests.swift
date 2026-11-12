@testable import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
@testable import SettingsFeature
import SwiftUI
import Testing
@testable import AppFeature

// The auth-gated root's session-recovery surfaces, on the production
// composition: the export replay after an in-session step-up (STEPUP,
// red-team L), the Reauth surface's sign-out (REAUTH-SIGNOUT, red-team M) and
// the degraded token mirror (DEGRADE, red-team O).

// MARK: - Red-team L

/// `app/app/api/book/_lib/http.ts:243-251`, byte for byte but the request id.
private let deployedReauthRequiredEnvelope = Data("""
{"error":{"code":"reauth_required","message":"Please re-authenticate to continue. This action requires a recent sign-in.","requestId":"req-reauth","details":{"reauth":true}}}
""".utf8)

/// `GET /book/me/export` calls `requireRecentAuth(user, 10)`
/// (`app/app/api/book/me/export/route.ts:97-98`); a stale sign-in answers the
/// envelope `app/app/api/book/_lib/http.ts:243-251` sends. The production
/// `APIClient` parks the GET on a step-up waiter, and once the reader confirms
/// who they are the GET is sent exactly once more.
@Suite("Export replay after step-up", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ExportReauthCompositionTests {
    private let subject = "export-reauth-a"

    private actor Transport {
        private(set) var exportRequests = 0
        func answer(_ request: URLRequest) -> ScriptedHTTPReply {
            guard request.url?.path == "/book/me/export" else {
                return ScriptedHTTPReply(status: 200, body: Data("{}".utf8))
            }
            exportRequests += 1
            return exportRequests == 1
                ? ScriptedHTTPReply(status: 401, body: deployedReauthRequiredEnvelope)
                : ScriptedHTTPReply(status: 200, body: Data(#"{"profile":{"id":"export-reauth-a"}}"#.utf8))
        }
    }

    @Test("a reauth_required export is sent once more after the reader confirms who they are, and the file is shared")
    func exportRetriesOnceAfterStepUp() async throws {
        let prior = makeRecoveryTokens(subject: subject, authTimeOffset: -3_600, marker: "prior")
        let renewed = makeRecoveryTokens(subject: subject, authTimeOffset: 5, marker: "renewed")
        let store = InMemoryTokenStore(tokens: prior)
        let cognito = PasswordStepUpCognitoClient(subject: subject, current: prior, renewed: renewed)
        let host = makeStackHost()
        let identity = try #require(SessionIdentity(
            subject: subject, username: "reader", email: "reader@example.com", source: .cognitoUserPool
        ))
        let session = SessionManager(
            authService: AuthService(config: makeStackConfig(host: host).value, tokenStore: store, sessionClient: cognito),
            testIdentity: identity
        )
        let transport = Transport()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { await transport.answer($0) }
        let scope = try await makeProductionSessionScope(
            session: session, identity: identity, host: host, urlSession: urlSession
        )
        let graph = try #require(scope.graph)
        let exportsRoot = FileManager.default.temporaryDirectory.appending(path: "cf-export-reauth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: exportsRoot) }
        let settings = SettingsModel(
            repository: graph.settingsRepository,
            preferences: graph.preferences,
            onSignOut: {},
            accountContext: graph.context,
            workPermit: graph.permit,
            exportAccountsRoot: exportsRoot
        )

        let export = Task { await settings.requestExport() }
        defer { export.cancel() }
        #expect(await stackEventually { session.stepUpWaiterCount == 1 }, "the export never asked for a step-up")
        #expect(session.stepUpPresentation == .sheet, "an export is confirmed on the app's Reauth sheet")

        await session.reauthenticate(password: "correct horse")

        #expect(await stackEventually { settings.exportFile != nil || settings.exportFailure != nil })
        #expect(settings.exportFile != nil, "the replayed export must reach the share sheet")
        #expect(settings.exportFailure == nil)
        #expect(await transport.exportRequests == 2, "exactly one replay")
        #expect(session.authState == .signedIn(identity))
    }
}

/// A Cognito stand-in for a password step-up: the session it holds refreshes,
/// its sign-out clears it, and a sign-in installs `renewed`.
actor PasswordStepUpCognitoClient: CognitoSessionClient {
    private let subject: String
    private var current: StoredTokens?
    private let renewed: StoredTokens
    private(set) var signInCount = 0

    init(subject: String, current: StoredTokens, renewed: StoredTokens) {
        self.subject = subject
        self.current = current
        self.renewed = renewed
    }

    func signIn(username: String, password: String) async throws -> CognitoSignInOutcome {
        signInCount += 1
        current = renewed
        return .signedIn
    }

    func fetchSession(forceRefresh: Bool) async throws -> CognitoSessionSnapshot {
        CognitoSessionSnapshot(isSignedIn: current != nil, tokens: current)
    }

    func currentUser() async throws -> CognitoUserSnapshot {
        CognitoUserSnapshot(userId: subject, username: "reader", email: nil)
    }

    func signOut() async -> CognitoSignOutOutcome {
        current = nil
        return .signedOutLocally
    }

    func signInWithHostedUI(_ provider: AuthProvider) async throws -> CognitoHostedUISignInOutcome { .cancelled }
    func signUp(username: String, password: String, email: String, name: String?) async throws -> SignUpStep { .done }
    func confirmSignUp(username: String, code: String) async throws {}
    func resendCode(username: String) async throws {}
    func resetPassword(username: String) async throws {}
    func confirmResetPassword(username: String, newPassword: String, code: String) async throws {}
}

/// Cognito-shaped tokens: `iat` now, `auth_time` `authTimeOffset` seconds from
/// now, an `email`, and an `exp` an hour out.
func makeRecoveryTokens(subject: String, authTimeOffset: TimeInterval, marker: String) -> StoredTokens {
    func encoded(_ json: String) -> String {
        Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    let now = Int(Date().timeIntervalSince1970)
    let payload = #"{"sub":"\#(subject)","email":"reader@example.com","iat":\#(now),"exp":\#(now + 3_600),"#
        + #""auth_time":\#(now + Int(authTimeOffset)),"marker":"\#(marker)"}"#
    return StoredTokens(
        idToken: encoded(#"{"alg":"none","typ":"JWT"}"#) + "." + encoded(payload) + ".unsigned",
        accessToken: "access-\(marker)",
        refreshToken: "refresh-\(marker)",
        expiresAt: Date(timeIntervalSince1970: TimeInterval(now + 3_600))
    )
}

// MARK: - Red-team M

/// REAUTH-SIGNOUT (CL-090), invariant 16: the Reauth surface's sign-out runs
/// through `SessionCoordinator`'s transaction, so a local sign-out that fails
/// raises the SignOutFailure alert and the surface stays up.
@Suite("Reauth surface sign-out routing")
@MainActor
struct ReauthSignOutRoutingTests {
    private func makeModel(signOutSucceeds: Bool) async throws -> (AppModel, SessionManager) {
        let identity = try #require(SessionIdentity(
            subject: "reauth-signout-a", username: "Reader", email: nil, source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeRecoveryTokens(
                subject: identity.subject, authTimeOffset: -3_600, marker: "a"
            )),
            hermeticIdentity: identity,
            hermeticSignOut: { signOutSucceeds }
        )
        let model = makeTestAppModel(session: session, scopeBuilder: { SessionScope(context: $0) })
        await model.reconcileCurrentSession()
        try #require(model.activeSessionScope != nil)
        return (model, session)
    }

    @Test("a failed local sign-out from the Reauth surface raises the alert and keeps the surface")
    func failedLocalSignOutRaisesAlertAndKeepsSurface() async throws {
        let (model, session) = try await makeModel(signOutSucceeds: false)
        let waiter = Task { try await session.stepUp(forAccountID: "reauth-signout-a") }
        #expect(await stackEventually { session.stepUpWaiterCount == 1 })
        let surface = ReauthSurfaceActions(model: model)
        #expect(surface.isPresented)

        await surface.signOut()

        #expect(model.showsSignOutFailure, "the failure is reported, never passed off as success")
        #expect(surface.isPresented, "the Reauth surface stays until a sign-out is confirmed")
        #expect(await failsWithinBound(waiter))

        surface.dismiss()
        #expect(!surface.isPresented)
    }

    @Test("a confirmed sign-out from the Reauth surface releases it")
    func confirmedSignOutReleasesSurface() async throws {
        let (model, session) = try await makeModel(signOutSucceeds: true)
        let waiter = Task { try await session.stepUp(forAccountID: "reauth-signout-a") }
        #expect(await stackEventually { session.stepUpWaiterCount == 1 })
        let surface = ReauthSurfaceActions(model: model)

        await surface.signOut()

        #expect(!model.showsSignOutFailure)
        #expect(!surface.isPresented)
        #expect(session.authState == .signedOut)
        #expect(await failsWithinBound(waiter))
    }

    @Test("a step-up a sheet hosts in place never puts the app's Reauth sheet over it")
    func inlineStepUpDoesNotPresentTheSheet() async throws {
        let (model, session) = try await makeModel(signOutSucceeds: true)
        let waiter = Task { try await session.stepUp(forAccountID: "reauth-signout-a", presentation: .inline) }
        #expect(await stackEventually { session.stepUpWaiterCount == 1 })

        #expect(!ReauthSurfaceActions(model: model).isPresented)
        session.cancelStepUp()
        #expect(await failsWithinBound(waiter))
    }
}

// MARK: - Red-team O

/// DEGRADE (CL-031), invariant 19: a corrupt token mirror blocks the signed-in
/// shell with an explanation and exactly one action, "Sign in again", which
/// performs the consented reset and lands on the entry surface.
@Suite("Degraded token mirror surface")
@MainActor
struct LocalAuthDegradeSurfaceTests {
    /// A Keychain item whose bytes cannot be decoded until a consented reset
    /// clears them.
    private final class CorruptibleTokenStore: TokenStoring, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (corrupt: true, resets: 0))
        var resetCount: Int { state.withLock { $0.resets } }

        func save(_ tokens: StoredTokens) throws {}
        func load() throws -> StoredTokens? {
            if state.withLock({ $0.corrupt }) { throw PersistenceError.invalidTokenData }
            return nil
        }
        func delete() throws { state.withLock { $0.corrupt = false } }
        func resetWithConsent(_ consent: LocalResetConsent) throws -> Bool {
            guard consent.isGranted else { return false }
            state.withLock {
                $0.corrupt = false
                $0.resets += 1
            }
            return true
        }
    }

    @Test("a degraded mirror blocks the shell with one reset action that lands signed out")
    func degradedMirrorBlocksWithOneResetAction() async throws {
        let identity = try #require(SessionIdentity(
            subject: "degraded-surface-a", username: "Reader", email: nil, source: .cognitoUserPool
        ))
        let store = CorruptibleTokenStore()
        let session = SessionManager(tokenStore: store, hermeticIdentity: identity)
        let model = makeTestAppModel(session: session, scopeBuilder: { SessionScope(context: $0) })
        await model.reconcileCurrentSession()
        try #require(model.activeSessionScope != nil)
        #expect(!model.presentsLocalAuthDegradedState)

        await #expect(throws: LocalAuthDegraded.self) {
            _ = try await session.validToken(forAccountID: identity.subject)
        }
        #expect(model.presentsLocalAuthDegradedState, "the degrade must reach the composed root")

        // The surface the root draws offers exactly one action.
        let drawnSurface = drawnViewTypeNames(LocalAuthDegradedView(reason: .corruptTokenData, onSignInAgain: {}))
        #expect(drawnSurface.filter { $0.hasPrefix("Button<") }.count == 1, "\(drawnSurface)")
        #expect(String(localized: LocalAuthDegradedContent.message(for: .corruptTokenData)).contains("Sign in again"))

        await model.resetDegradedLocalAuth()
        await model.reconcileCurrentSession()

        #expect(store.resetCount == 1, "the consented reset ran")
        #expect(session.authState == .signedOut)
        #expect(session.localAuthDegrade == nil)
        #expect(!model.presentsLocalAuthDegradedState)
        #expect(model.activeSessionScope == nil)
        #expect(model.canPresentSignedOutEntry, "the reader lands on the entry surface")
    }

    @Test("a reset whose item survives the re-read records the mirror debt and still lands signed out")
    func survivingItemAfterResetIsARecordedDebt() async throws {
        let identity = try #require(SessionIdentity(
            subject: "degraded-surface-b", username: "Reader", email: nil, source: .cognitoUserPool
        ))
        let store = StubbornCorruptTokenStore()
        let session = SessionManager(tokenStore: store, hermeticIdentity: identity)
        let debts = UserDefaultsTokenMirrorDebtStore(
            defaults: try #require(UserDefaults(suiteName: "cf-degraded-debt-\(UUID().uuidString)"))
        )
        session.sessionRecords = SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: debts)
        await #expect(throws: LocalAuthDegraded.self) {
            _ = try await session.validToken(forAccountID: identity.subject)
        }

        #expect(await session.resetDegradedLocalAuth() == false)

        #expect(debts.isOwed, "an item the reset could not remove is owed, never read back as a session")
        #expect(session.authState == .signedOut)
        #expect(session.localAuthDegrade == nil)
    }

    /// A Keychain item no reset can remove.
    private final class StubbornCorruptTokenStore: TokenStoring, @unchecked Sendable {
        func save(_ tokens: StoredTokens) throws {}
        func load() throws -> StoredTokens? { throw PersistenceError.invalidTokenData }
        func delete() throws {}
        func resetWithConsent(_ consent: LocalResetConsent) throws -> Bool { consent.isGranted }
    }

    @Test("the root draws the degraded surface ahead of the auth-gated content")
    func rootComposesTheDegradedSurface() throws {
        let source = try appRootViewSourceWithoutComments()
        #expect(source.contains("if model.presentsLocalAuthDegradedState {"))
        #expect(source.contains("LocalAuthDegradedView(reason: model.session.localAuthDegrade) { await model.resetDegradedLocalAuth() }"))
        #expect(source.contains(".reauthSurface(model: model)"))
    }
}

/// Whether `task` fails within two seconds. A task still waiting then is
/// cancelled, so the test reports it instead of hanging.
@MainActor
func failsWithinBound(_ task: Task<Void, Error>) async -> Bool {
    let timeout = Task {
        try? await Task.sleep(for: .seconds(2))
        task.cancel()
    }
    defer { timeout.cancel() }
    let result = await task.result
    guard case .failure(let error) = result else { return false }
    return !(error is CancellationError)
}
