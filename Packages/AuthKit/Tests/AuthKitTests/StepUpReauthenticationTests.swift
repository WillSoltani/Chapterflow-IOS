@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// STEPUP (CL-092, OD-13), invariants 11, 12 and 14; red-team H, I and J.
///
/// A `reauth_required` parks its request on a step-up waiter. The reader
/// re-authenticates the SAME account in place; the waiter resumes only for a
/// fresh authentication (`auth_time` after the step-up began) of the same
/// subject in the same session generation. Cancel and the deadline resolve the
/// waiter with nothing consumed. A failure after Amplify's session was left
/// (O2 Q1: there is no non-consuming password check) ends the session with the
/// session-expired notice, never a nominally signed-in session that cannot
/// refresh.
@Suite("In-session step-up", .timeLimit(.minutes(1)))
@MainActor
struct StepUpReauthenticationTests {
    private static let email = "reader@example.com"

    private struct Harness {
        let client: ScriptedCognitoSessionClient
        let store: InMemoryTokenStore
        let session: SessionManager
        let notices: UserDefaultsAccountLifecycleNoticeStore
        let identity: SessionIdentity
        let renewed: StoredTokens
    }

    /// A signed-in session for subject A whose last authentication was an hour
    /// ago. The next sign-in proves `renewed`: subject `newSubject`,
    /// authenticated `authTimeOffset` seconds from now.
    private func makeHarness(
        newSubject: String = subjectA,
        authTimeOffset: TimeInterval = 5,
        cognitoUsername: String? = nil,
        config: AppConfig = makeAuthConfig()
    ) throws -> Harness {
        let prior = makeStepUpTokens(
            subject: subjectA, authTimeOffset: -3_600, cognitoUsername: cognitoUsername, marker: "prior"
        )
        let renewed = makeStepUpTokens(
            subject: newSubject, authTimeOffset: authTimeOffset, cognitoUsername: cognitoUsername, marker: "renewed"
        )
        let store = InMemoryTokenStore(tokens: prior)
        let notices = UserDefaultsAccountLifecycleNoticeStore(
            defaults: try #require(UserDefaults(suiteName: "test.authkit.stepup.\(UUID().uuidString)"))
        )
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: prior),
            user: .init(userId: subjectA, username: "reader", email: nil),
            suspendSignIn: true,
            signInSession: .init(isSignedIn: true, tokens: renewed)
        )
        let service = AuthService(
            config: config,
            tokenStore: store,
            sessionClient: client,
            sessionRecords: SessionEndRecords(notices: notices, mirrorDebt: NoopTokenMirrorDebtStore())
        )
        let identity = try #require(SessionIdentity(
            subject: subjectA, username: "reader", email: Self.email, source: .cognitoUserPool
        ))
        let session = SessionManager(authService: service, testIdentity: identity)
        return Harness(
            client: client, store: store, session: session, notices: notices, identity: identity, renewed: renewed
        )
    }

    private func registerWaiter(
        _ harness: Harness,
        presentation: StepUpPresentation = .sheet
    ) async -> Task<Void, Error> {
        let session = harness.session
        let waiter = Task { try await session.stepUp(forAccountID: subjectA, presentation: presentation) }
        await waitForStepUpWaiters(1, on: session)
        return waiter
    }

    // MARK: Red-team H

    @Test("a fresh re-authentication of the same subject resumes the waiter with no teardown")
    func sameSubjectFreshAuthTimeResumesWaiterWithoutTeardown() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let generation = session.sessionGeneration
        let waiter = await registerWaiter(harness)
        #expect(session.stepUpPresentation == .sheet)
        #expect(session.stepUpMethod == .password(email: Self.email))

        let attempt = start { await session.reauthenticate(password: "correct horse") }
        try #require(await eventually { await harness.client.signInCallCount >= 1 }, "the password was never tried")
        // While the provider is between sessions nothing outside the flow sees
        // a signed-out app: the scope stays, the identity stays.
        #expect(session.authState == .reauthRequired)
        #expect(session.currentIdentity == harness.identity)
        await harness.client.releaseSignIn(with: .success(.signedIn))
        #expect(await eventually { attempt.isDone })

        guard case .success? = await resolution(of: waiter) else {
            Issue.record("the waiter must resume")
            return
        }
        #expect(session.authState == .signedIn(harness.identity))
        #expect(session.currentIdentity == harness.identity)
        #expect(session.sessionGeneration == generation, "no sign-out or session end ran")
        #expect(session.stepUpWaiterCount == 0)
        #expect(session.stepUpAttempt == .idle)
        #expect(try harness.store.load() == harness.renewed, "the renewed session is what refreshes now")
        #expect(await harness.client.signInPasswords == ["correct horse"])
        #expect(harness.notices.takePending() == nil)
    }

    @Test("a re-authentication whose auth_time is not after the step-up began replays nothing and keeps the session")
    func staleAuthTimeReplaysNothing() async throws {
        let harness = try makeHarness(authTimeOffset: -600)
        let session = harness.session
        let generation = session.sessionGeneration
        let waiter = await registerWaiter(harness)

        let attempt = start { await session.reauthenticate(password: "correct horse") }
        try #require(await eventually { await harness.client.signInCallCount >= 1 })
        await harness.client.releaseSignIn(with: .success(.signedIn))
        #expect(await eventually { attempt.isDone })

        expectReauthRequired(await resolution(of: waiter))
        #expect(session.authState == .signedIn(harness.identity))
        #expect(session.sessionGeneration == generation)
        #expect(try harness.store.load() == harness.renewed)
    }

    // MARK: Red-team I

    @Test("a different subject ends the session, replays nothing and leaves an empty mirror")
    func differentSubjectEndsSessionAndResumesNothing() async throws {
        let harness = try makeHarness(newSubject: subjectB)
        let session = harness.session
        let waiter = await registerWaiter(harness)

        let attempt = start { await session.reauthenticate(password: "someone else's") }
        try #require(await eventually { await harness.client.signInCallCount >= 1 })
        await harness.client.setUser(.init(userId: subjectB, username: "other", email: nil))
        await harness.client.releaseSignIn(with: .success(.signedIn))
        #expect(await eventually { attempt.isDone })

        guard case .failure? = await resolution(of: waiter) else {
            Issue.record("a different subject must fail the waiter")
            return
        }
        #expect(session.authState == .signedOut)
        #expect(session.currentIdentity == nil)
        #expect(try harness.store.load() == nil)
        #expect(harness.notices.takePending() == .sessionExpired)
    }

    // MARK: Red-team J

    @Test("cancel leaves the prior session signed in and resolves the waiter; nothing is consumed")
    func cancelLeavesSessionSignedInAndWaiterResolves() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let generation = session.sessionGeneration
        let prior = try harness.store.load()
        let waiter = await registerWaiter(harness)

        session.cancelStepUp()

        let outcome = await resolution(of: waiter)
        guard case .failure(let error)? = outcome, case .reauthRequired? = error as? AppError else {
            Issue.record("cancel must resolve the waiter with reauth_required, got \(String(describing: outcome))")
            return
        }
        #expect(session.authState == .signedIn(harness.identity))
        #expect(session.sessionGeneration == generation)
        #expect(try harness.store.load() == prior)
        #expect(await harness.client.signOutCallCount == 0, "nothing left the provider session")
    }

    @Test("the waiter's deadline resolves it without the reader doing anything")
    func deadlineResolvesWaiter() async throws {
        let harness = try makeHarness()
        let session = harness.session
        session.stepUpWaiterDeadline = .milliseconds(50)
        let waiter = await registerWaiter(harness)

        let outcome = await resolution(of: waiter)
        guard case .failure(let error)? = outcome, case .reauthRequired? = error as? AppError else {
            Issue.record("the deadline must resolve the waiter with reauth_required, got \(String(describing: outcome))")
            return
        }
        #expect(session.authState == .signedIn(harness.identity))
        #expect(await harness.client.signOutCallCount == 0)
    }

    // MARK: Invariant 14's fallback and the unconsumed failure

    @Test("a wrong password ends the consumed session with the session-expired notice")
    func wrongPasswordEndsSessionWithExpiryNotice() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let waiter = await registerWaiter(harness)

        let attempt = start { await session.reauthenticate(password: "wrong") }
        try #require(await eventually { await harness.client.signInCallCount >= 1 })
        await harness.client.releaseSignIn(with: .failure(AuthError.notAuthorized("Incorrect username or password.", "", nil)))
        #expect(await eventually { attempt.isDone })

        guard case .failure? = await resolution(of: waiter) else {
            Issue.record("a wrong password must fail the waiter")
            return
        }
        #expect(session.authState == .signedOut, "never nominally signed in on a session that cannot refresh")
        #expect(session.currentIdentity == nil)
        #expect(try harness.store.load() == nil)
        #expect(harness.notices.takePending() == .sessionExpired)
    }

    @Test("an unreachable Cognito stops the attempt before anything is consumed")
    func unreachableCognitoConsumesNothing() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let waiter = await registerWaiter(harness)
        await harness.client.failRefreshes(with: amplifyOfflineTokensError())

        let attempt = start { await session.reauthenticate(password: "correct horse") }
        #expect(await eventually { attempt.isDone }, "an unreachable Cognito must stop the attempt, not park it")

        guard case .failed = session.stepUpAttempt else {
            Issue.record("expected a stated, unconsumed failure, got \(session.stepUpAttempt)")
            return
        }
        #expect(session.authState == .reauthRequired, "the reader may try again or cancel")
        #expect(await harness.client.signOutCallCount == 0)
        #expect(await harness.client.signInCallCount == 0)
        session.cancelStepUp()
        expectReauthRequired(await resolution(of: waiter))
        #expect(session.authState == .signedIn(harness.identity))
    }

    // MARK: Method and presentation

    @Test("the method comes from the verified token: a federated user goes back through its own provider")
    func federatedMethodComesFromTheToken() async throws {
        let configured = try makeHarness(cognitoUsername: "Google_1234567890", config: makeFederatedConfig())
        #expect(configured.session.stepUpMethod == .provider(.google))

        let unconfigured = try makeHarness(cognitoUsername: "Google_1234567890")
        #expect(unconfigured.session.stepUpMethod == .unavailable, "a provider this build does not offer cannot re-authenticate")

        let identities = makeStepUpTokens(
            subject: subjectA, authTimeOffset: 0, identitiesProvider: "SignInWithApple", marker: "apple"
        )
        try configured.store.save(identities)
        #expect(configured.session.stepUpMethod == .provider(.apple))
    }

    @Test("a federated step-up re-authenticates through the provider the token names and resumes the waiter")
    func federatedStepUpUsesTheTokensProvider() async throws {
        let harness = try makeHarness(cognitoUsername: "Google_1234567890", config: makeFederatedConfig())
        let waiter = await registerWaiter(harness)

        let attempt = start { await harness.session.reauthenticateWithProvider() }
        #expect(await eventually { attempt.isDone })

        guard case .success? = await resolution(of: waiter) else {
            Issue.record("the waiter must resume")
            return
        }
        #expect(await harness.client.hostedUIProviders == [.google])
        #expect(harness.session.authState == .signedIn(harness.identity))
        #expect(try harness.store.load() == harness.renewed)
    }

    @Test("a step-up the asking surface hosts is drawn inline; any other waiter puts it on the sheet")
    func presentationFollowsTheWaiters() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let inline = await registerWaiter(harness, presentation: .inline)
        #expect(session.stepUpPresentation == .inline)

        let sheet = Task { try await session.stepUp(forAccountID: subjectA) }
        await waitForStepUpWaiters(2, on: session)
        #expect(session.stepUpPresentation == .sheet)

        session.cancelStepUp()
        expectReauthRequired(await resolution(of: inline))
        expectReauthRequired(await resolution(of: sheet))
        #expect(session.stepUpPresentation == nil)
    }

    // MARK: A surface's waiter belongs to that surface (invariants 13 and 14)

    @Test("an in-place surface going away fails only its own waiter; the sheet's waiter stays")
    func inlineSurfaceDismissalResolvesOnlyItsWaiter() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let inline = await registerWaiter(harness, presentation: .inline)
        let sheet = Task { try await session.stepUp(forAccountID: subjectA) }
        await waitForStepUpWaiters(2, on: session)

        AccountStepUp(session: session, accountID: subjectA).cancel()

        expectReauthRequired(await resolution(of: inline))
        #expect(session.stepUpWaiterCount == 1, "the sheet's waiter is not the dismissed surface's")
        #expect(session.authState == .reauthRequired)
        #expect(session.stepUpPresentation == .sheet)

        session.cancelStepUp()
        expectReauthRequired(await resolution(of: sheet))

        // Alone, the dismissed surface's waiter leaves the session signed in:
        // nothing was consumed.
        let alone = await registerWaiter(harness, presentation: .inline)
        AccountStepUp(session: session, accountID: subjectA).cancel()
        expectReauthRequired(await resolution(of: alone))
        #expect(session.authState == .signedIn(harness.identity))
        #expect(session.stepUpWaiterCount == 0)
        #expect(await harness.client.signOutCallCount == 0)
    }

    @Test("a confirmation on the app's sheet resumes the sheet's waiter and replays nothing an in-place surface parked")
    func sheetConfirmationResumesOnlySheetWaiters() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let inline = await registerWaiter(harness, presentation: .inline)
        let sheet = Task { try await session.stepUp(forAccountID: subjectA) }
        await waitForStepUpWaiters(2, on: session)

        let attempt = start { await session.reauthenticate(password: "correct horse", on: .sheet) }
        try #require(await eventually { await harness.client.signInCallCount >= 1 })
        await harness.client.releaseSignIn(with: .success(.signedIn))
        #expect(await eventually { attempt.isDone })

        guard case .success? = await resolution(of: sheet) else {
            Issue.record("the sheet's waiter must resume")
            return
        }
        expectReauthRequired(await resolution(of: inline))
        #expect(session.authState == .signedIn(harness.identity))
        #expect(session.stepUpWaiterCount == 0)
        #expect(try harness.store.load() == harness.renewed)
    }

    @Test("a confirmation on the in-place surface resumes its own waiter and the sheet's")
    func inlineConfirmationResumesEveryWaiter() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let inline = await registerWaiter(harness, presentation: .inline)
        let sheet = Task { try await session.stepUp(forAccountID: subjectA) }
        await waitForStepUpWaiters(2, on: session)

        let attempt = start { await session.reauthenticate(password: "correct horse", on: .inline) }
        try #require(await eventually { await harness.client.signInCallCount >= 1 })
        await harness.client.releaseSignIn(with: .success(.signedIn))
        #expect(await eventually { attempt.isDone })

        guard case .success? = await resolution(of: inline), case .success? = await resolution(of: sheet) else {
            Issue.record("both waiters must resume for a confirmation on the surface that asked")
            return
        }
        #expect(session.authState == .signedIn(harness.identity))
    }

    // MARK: The form confirms on the surface that draws it

    @Test("the in-place form's password confirmation is on its own surface: its waiter and the sheet's resume")
    func inlineFormPasswordConfirmsOnItsOwnSurface() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let inline = await registerWaiter(harness, presentation: .inline)
        let sheet = Task { try await session.stepUp(forAccountID: subjectA) }
        await waitForStepUpWaiters(2, on: session)
        // With a sheet waiter too, the session alone would read the sheet: only
        // the form saying where it is drawn resumes the in-place waiter.
        #expect(session.stepUpPresentation == .sheet)

        let form = StepUpReauthenticationForm(sessionManager: session, presentation: .inline)
        let attempt = start { await form.submitPassword("correct horse") }
        try #require(await eventually { await harness.client.signInCallCount >= 1 })
        await harness.client.releaseSignIn(with: .success(.signedIn))
        #expect(await eventually { attempt.isDone })

        guard case .success? = await resolution(of: inline), case .success? = await resolution(of: sheet) else {
            Issue.record("a confirmation on the in-place form must resume the waiter it asked for")
            return
        }
        #expect(session.authState == .signedIn(harness.identity))
    }

    @Test("the sheet's form confirms on the sheet: a waiter an in-place surface parked replays nothing")
    func sheetFormPasswordConfirmsOnTheSheet() async throws {
        let harness = try makeHarness()
        let session = harness.session
        let inline = await registerWaiter(harness, presentation: .inline)
        let sheet = Task { try await session.stepUp(forAccountID: subjectA) }
        await waitForStepUpWaiters(2, on: session)

        let form = StepUpReauthenticationForm(sessionManager: session)
        let attempt = start { await form.submitPassword("correct horse") }
        try #require(await eventually { await harness.client.signInCallCount >= 1 })
        await harness.client.releaseSignIn(with: .success(.signedIn))
        #expect(await eventually { attempt.isDone })

        guard case .success? = await resolution(of: sheet) else {
            Issue.record("the sheet's waiter must resume")
            return
        }
        expectReauthRequired(await resolution(of: inline))
    }

    @Test("the in-place form's provider confirmation is on its own surface: its waiter and the sheet's resume")
    func inlineFormProviderConfirmsOnItsOwnSurface() async throws {
        let harness = try makeHarness(cognitoUsername: "Google_1234567890", config: makeFederatedConfig())
        let session = harness.session
        let inline = await registerWaiter(harness, presentation: .inline)
        let sheet = Task { try await session.stepUp(forAccountID: subjectA) }
        await waitForStepUpWaiters(2, on: session)
        #expect(session.stepUpPresentation == .sheet)

        let form = StepUpReauthenticationForm(sessionManager: session, presentation: .inline)
        let attempt = start { await form.submitProvider() }
        #expect(await eventually { attempt.isDone })

        guard case .success? = await resolution(of: inline), case .success? = await resolution(of: sheet) else {
            Issue.record("a confirmation on the in-place form must resume the waiter it asked for")
            return
        }
        #expect(await harness.client.hostedUIProviders == [.google])
        #expect(session.authState == .signedIn(harness.identity))
    }

    /// The view half the tests above cannot press: the form's controls send
    /// exactly those submits, and nothing else in the file re-authenticates.
    @Test("the form's controls send its own submits")
    func formControlsSendItsSubmits() throws {
        let view = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Sources/AuthKit/ReauthView.swift"),
            encoding: .utf8
        )
        #expect(view.contains("Task { await submitProvider() }"))
        #expect(view.contains("Task { await submitPassword(entered) }"))
        #expect(view.contains(".onSubmit(confirmPassword)"))
        #expect(view.contains("Button(action: confirmPassword)"))
        #expect(view.components(separatedBy: "sessionManager.reauthenticate(").count == 2)
        #expect(view.contains("await sessionManager.reauthenticate(password: entered, on: presentation)"))
        #expect(view.components(separatedBy: "sessionManager.reauthenticateWithProvider(").count == 2)
        #expect(view.contains("await sessionManager.reauthenticateWithProvider(on: presentation)"))
    }

    // MARK: WIPER, the entry surface's half

    @Test("the sign-out retention warning is handed over once, and a zero is never handed over")
    func retentionWarningIsTakenOnceAndNeverZero() throws {
        let session = SessionManager(tokenStore: InMemoryTokenStore())
        session.lastUnsyncedRetentionWarning = UnsyncedRetentionWarning(accountID: subjectA, retainedWriteCount: 2)
        #expect(session.takeUnsyncedRetentionWarning()?.retainedWriteCount == 2)
        #expect(session.takeUnsyncedRetentionWarning() == nil)

        session.lastUnsyncedRetentionWarning = UnsyncedRetentionWarning(accountID: subjectA, retainedWriteCount: 0)
        #expect(session.takeUnsyncedRetentionWarning() == nil)
    }

    /// Runs `operation` and reports when it has finished, so a test can wait
    /// for it boundedly instead of on a continuation nobody may resume.
    private func start(_ operation: @escaping @MainActor () async -> Void) -> Completion {
        let completion = Completion()
        Task { @MainActor in
            await operation()
            completion.isDone = true
        }
        return completion
    }

    @MainActor
    private final class Completion {
        var isDone = false
    }

    /// Polls `condition` for up to two seconds of real time.
    private func eventually(_ condition: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private func expectReauthRequired(
        _ outcome: Result<Void, Error>?,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard case .failure(let error)? = outcome, case .reauthRequired? = error as? AppError else {
            Issue.record("expected reauth_required, got \(String(describing: outcome))", sourceLocation: sourceLocation)
            return
        }
    }

    /// Waits for `task` for at most two seconds. A waiter that never resolves
    /// is cancelled so the test fails instead of hanging; `nil` means it had to
    /// be.
    private func resolution(of task: Task<Void, Error>) async -> Result<Void, Error>? {
        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            task.cancel()
        }
        defer { timeout.cancel() }
        let result = await task.result
        if timeout.isCancelled == false, case .failure(let error) = result, error is CancellationError {
            return nil
        }
        return result
    }
}

/// Tokens a step-up proves: `iat` now (a forced refresh mints them now), and
/// `auth_time` `authTimeOffset` seconds from now (a silent refresh never moves
/// it; only a real authentication does).
func makeStepUpTokens(
    subject: String,
    authTimeOffset: TimeInterval,
    cognitoUsername: String? = nil,
    identitiesProvider: String? = nil,
    email: String = "reader@example.com",
    marker: String
) -> StoredTokens {
    let now = Date().timeIntervalSince1970.rounded(.down)
    var claims: [String: Any] = [
        "sub": subject,
        "email": email,
        "iat": now,
        "exp": now + 3_600,
        "auth_time": now + authTimeOffset,
        "marker": marker,
    ]
    if let cognitoUsername { claims["cognito:username"] = cognitoUsername }
    if let identitiesProvider {
        claims["identities"] = [["providerName": identitiesProvider, "providerType": identitiesProvider]]
    }
    let header = Data(#"{"alg":"none","typ":"JWT"}"#.utf8).base64URLEncodedString()
    let payload = (try? JSONSerialization.data(withJSONObject: claims))?.base64URLEncodedString() ?? ""
    return StoredTokens(
        idToken: "\(header).\(payload).signature",
        accessToken: "access-\(marker)",
        refreshToken: "refresh-\(marker)",
        expiresAt: Date(timeIntervalSince1970: now + 3_600)
    )
}
