@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// VERIFY (CL-030): a person who signed up but did not enter their code can
/// always get back to the code screen, even after relaunching.
///
/// Every test drives the real `AuthFlowModel`, `AuthService` and `SessionManager`
/// over a scripted `CognitoSessionClient`. "Relaunch" is a fresh model on the
/// same `UserDefaults`, with nothing else carried over.
@Suite("Pending email verification")
@MainActor
struct PendingVerificationTests {
    private let username = "reader@example.com"
    private let password = "correct horse battery staple"
    private let codeMessage = "The verification code is incorrect. Please try again."

    private struct Harness {
        let client: ScriptedCognitoSessionClient
        let session: SessionManager
        let service: AuthService
        let defaults: UserDefaults

        @MainActor
        func makeModel() -> AuthFlowModel {
            AuthFlowModel(
                authService: service,
                sessionManager: session,
                lifecycleNoticeStore: NoopAccountLifecycleNoticeStore(),
                pendingVerificationStore: UserDefaultsPendingVerificationStore(defaults: defaults)
            )
        }
    }

    /// A client whose every sign-in, once allowed through, verifies as subject A.
    private func makeHarness() throws -> Harness {
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: true, tokens: makeSessionTokens()),
            user: .init(userId: subjectA, username: username, email: username)
        )
        let service = AuthService(config: makeAuthConfig(), tokenStore: InMemoryTokenStore(), sessionClient: client)
        let defaults = try #require(UserDefaults(suiteName: "test.authkit.verify.\(UUID().uuidString)"))
        return Harness(client: client, session: SessionManager(authService: service), service: service, defaults: defaults)
    }

    /// Signs up through the model, stopping at the code screen as Cognito does.
    private func signedUpModel(_ harness: Harness) async -> AuthFlowModel {
        let model = harness.makeModel()
        model.signUpEmail = username
        model.signUpPassword = password
        await model._signUp()
        return model
    }

    private func typeCode(_ model: AuthFlowModel) {
        model.verifyCode = "123456"
    }

    private func amplifyShape(_ cognito: AWSCognitoAuthError) -> AuthError {
        .service("Cognito rejected the request", "Retry the operation", cognito)
    }

    // MARK: Invariant 3: stored at device level, username only

    @Test("the pending username survives relaunch, and Welcome offers Verify")
    func pendingUsernameSurvivesRelaunchAndWelcomeOffersVerify() async throws {
        let harness = try makeHarness()
        let first = await signedUpModel(harness)
        #expect(first.navigationPath == [.verifyEmail])

        let relaunched = harness.makeModel()
        #expect(relaunched.hasPendingVerification)
        #expect(relaunched.pendingEmail == username)
        #expect(relaunched.navigationPath.isEmpty)

        relaunched.openPendingVerification()
        #expect(relaunched.navigationPath == [.verifyEmail])
        #expect(relaunched.pendingEmail == username)

        // Nothing this feature wrote holds the password, under any key.
        for (key, value) in harness.defaults.dictionaryRepresentation() {
            #expect(!"\(value)".contains(password), "\(key)")
        }
        let stored = try #require(UserDefaultsPendingVerificationStore(defaults: harness.defaults).load())
        #expect(stored.email == username)
        #expect(await harness.client.signUpUsernames == [stored.username])
    }

    @Test("the pending username survives Back to Welcome")
    func pendingUsernameSurvivesBack() async throws {
        let model = await signedUpModel(try makeHarness())
        model.popToRoot()
        #expect(model.hasPendingVerification)
        #expect(model.pendingEmail == username)
    }

    @Test("a sign-up that needs no confirmation leaves nothing pending")
    func completedSignUpLeavesNothingPending() async throws {
        let harness = try makeHarness()
        await harness.client.answerSignUp(with: .done)
        let model = await signedUpModel(harness)
        #expect(!model.hasPendingVerification)
        #expect(!harness.makeModel().hasPendingVerification)
        #expect(await harness.client.signInPasswords == [password])
    }

    @Test("a sign-up Cognito refused leaves nothing pending and says why")
    func refusedSignUpLeavesNothingPending() async throws {
        let harness = try makeHarness()
        await harness.client.failAccountOperations(with: amplifyShape(.usernameExists))
        let model = await signedUpModel(harness)
        #expect(!model.hasPendingVerification)
        #expect(model.navigationPath.isEmpty)
        #expect(model.toastMessage == "An account with this email already exists.")
    }

    @Test("a confirmed code clears the pending username")
    func confirmedCodeClearsPending() async throws {
        let harness = try makeHarness()
        _ = await signedUpModel(harness)
        let relaunched = harness.makeModel()
        typeCode(relaunched)
        await relaunched._confirmEmail()
        #expect(!relaunched.hasPendingVerification)
        #expect(!harness.makeModel().hasPendingVerification)
    }

    @Test("a successful sign-in as that username clears it, whatever the case")
    func signInAsThatUsernameClearsPending() async throws {
        let harness = try makeHarness()
        _ = await signedUpModel(harness)
        let model = harness.makeModel()
        model.logInEmail = "Reader@Example.com"
        model.logInPassword = password
        await model._logIn()
        #expect(!model.hasPendingVerification)
        #expect(!harness.makeModel().hasPendingVerification)
    }

    @Test("a sign-in as someone else leaves it in place")
    func signInAsAnotherUserKeepsPending() async throws {
        let harness = try makeHarness()
        _ = await signedUpModel(harness)
        let model = harness.makeModel()
        model.logInEmail = "someone.else@example.com"
        model.logInPassword = password
        await model._logIn()
        #expect(model.hasPendingVerification)
        #expect(model.pendingEmail == username)
    }

    @Test("a failed sign-in as that username leaves it in place")
    func failedSignInKeepsPending() async throws {
        let harness = try makeHarness()
        _ = await signedUpModel(harness)
        await harness.client.failSignIns(with: AuthError.notAuthorized("Incorrect", "Check", nil))
        let model = harness.makeModel()
        model.logInEmail = username
        model.logInPassword = "wrong"
        await model._logIn()
        #expect(model.hasPendingVerification)
        #expect(model.toastMessage == "The email or password is incorrect.")
    }

    @Test("an explicit dismiss clears it")
    func dismissClearsPending() async throws {
        let harness = try makeHarness()
        _ = await signedUpModel(harness)
        let model = harness.makeModel()
        model.dismissPendingVerification()
        #expect(!model.hasPendingVerification)
        #expect(model.pendingEmail.isEmpty)
        #expect(!harness.makeModel().hasPendingVerification)
    }

    // MARK: Invariant 4: every way back reaches the same screen

    /// Amplify returns `.confirmSignUp` from a UserNotConfirmed sign-in
    /// (`UserPoolSignInHelper.swift:62-65`); the thrown form is the other shape
    /// the same failure takes. Both must reach the code screen.
    enum UnconfirmedShape: String, CaseIterable, CustomTestStringConvertible {
        case returnedNextStep, thrownError
        var testDescription: String { rawValue }
    }

    @Test("an unconfirmed log-in opens the code screen for the typed email", arguments: UnconfirmedShape.allCases)
    func unconfirmedLogInOpensVerifyEmailForTypedEmail(_ shape: UnconfirmedShape) async throws {
        let harness = try makeHarness()
        switch shape {
        case .returnedNextStep:
            await harness.client.answerSignIn(with: .confirmSignUp)
        case .thrownError:
            await harness.client.failSignIns(with: amplifyShape(.userNotConfirmed))
        }
        let model = harness.makeModel()
        model.navigate(to: .logIn)
        model.logInEmail = username
        model.logInPassword = password

        await model._logIn()

        #expect(model.navigationPath == [.logIn, .verifyEmail])
        #expect(model.pendingEmail == username)
        #expect(model.toastIsError == false)
        #expect(harness.session.authState == .signedOut)
        #expect(harness.makeModel().pendingEmail == username)
    }

    @Test("a stale code from an earlier attempt is not carried onto the code screen")
    func openingVerificationStartsWithNoCode() async throws {
        let harness = try makeHarness()
        await harness.client.answerSignIn(with: .confirmSignUp)
        let model = harness.makeModel()
        model.verifyCode = "999999"
        model.logInEmail = username
        model.logInPassword = password
        await model._logIn()
        #expect(model.verifyCode.isEmpty)

        let relaunched = harness.makeModel()
        relaunched.verifyCode = "999999"
        relaunched.openPendingVerification()
        #expect(relaunched.verifyCode.isEmpty)
    }

    @Test("Resend after relaunch reaches Cognito for that username")
    func resendAfterRelaunchTargetsThePendingUsername() async throws {
        let harness = try makeHarness()
        _ = await signedUpModel(harness)
        let relaunched = harness.makeModel()
        relaunched.openPendingVerification()
        await relaunched._resendCode()
        #expect(await harness.client.resentUsernames == harness.client.signUpUsernames)
        #expect(relaunched.toastIsError == false)
    }

    // MARK: Invariant 5: no password, no sign-in

    @Test("a confirm after relaunch routes to Log In and never signs in with an empty password")
    func confirmAfterRelaunchRoutesToLogInWithoutSignIn() async throws {
        let harness = try makeHarness()
        _ = await signedUpModel(harness)
        let relaunched = harness.makeModel()
        relaunched.openPendingVerification()
        typeCode(relaunched)

        await relaunched._confirmEmail()

        #expect(await harness.client.confirmedUsernames == harness.client.signUpUsernames)
        #expect(await harness.client.signInCallCount == 0)
        #expect(relaunched.navigationPath == [.logIn])
        #expect(relaunched.logInEmail == username)
        #expect(relaunched.toastIsError == false)
        #expect(relaunched.toastMessage?.contains("verified") == true)
    }

    @Test("in the same session the held password signs in automatically")
    func confirmInSameSessionSignsIn() async throws {
        let harness = try makeHarness()
        let model = await signedUpModel(harness)
        typeCode(model)

        await model._confirmEmail()

        #expect(await harness.client.signInPasswords == [password])
        #expect(harness.session.currentIdentity?.subject == subjectA)
        #expect(!model.hasPendingVerification)
    }

    @Test("a password held for a different address is never used")
    func heldPasswordForAnotherUsernameIsNotUsed() async throws {
        let harness = try makeHarness()
        let model = await signedUpModel(harness)
        model.signUpEmail = "typo@example.com"
        typeCode(model)

        await model._confirmEmail()

        #expect(await harness.client.signInCallCount == 0)
        #expect(model.navigationPath == [.logIn])
        #expect(model.logInEmail == username)
    }

    @Test("the password typed at Log In signs in after the code")
    func confirmAfterUnconfirmedLogInUsesThatPassword() async throws {
        let harness = try makeHarness()
        await harness.client.answerSignIn(with: .confirmSignUp)
        let model = harness.makeModel()
        model.logInEmail = username
        model.logInPassword = password
        await model._logIn()
        // The failed attempt ended Amplify's session; the next one starts a new one.
        await harness.client.answerSignIn(with: .signedIn)
        await harness.client.setSession(.init(isSignedIn: true, tokens: makeSessionTokens()))
        typeCode(model)

        await model._confirmEmail()

        #expect(await harness.client.signInPasswords == [password, password])
        #expect(harness.session.currentIdentity?.subject == subjectA)
    }

    @Test("a confirmed code whose sign-in then fails reaches Log In, not a spent code screen")
    func confirmedCodeWithFailedSignInRoutesToLogIn() async throws {
        let harness = try makeHarness()
        let model = await signedUpModel(harness)
        await harness.client.failSignIns(with: URLError(.notConnectedToInternet))
        typeCode(model)

        await model._confirmEmail()

        #expect(model.navigationPath == [.logIn])
        #expect(model.logInEmail == username)
        #expect(!model.hasPendingVerification)
        #expect(model.toastMessage?.contains("verified") == true)
    }

    // MARK: A code Cognito refused changes nothing

    @Test("a wrong code keeps the screen and the pending username, and says so")
    func wrongCodeStaysOnTheCodeScreen() async throws {
        let harness = try makeHarness()
        let model = await signedUpModel(harness)
        await harness.client.failAccountOperations(with: amplifyShape(.codeMismatch))
        typeCode(model)

        await model._confirmEmail()

        #expect(model.navigationPath == [.verifyEmail])
        #expect(model.hasPendingVerification)
        #expect(model.toastMessage == codeMessage)
        #expect(await harness.client.signInCallCount == 0)
    }

    @Test("a code for a user who is no longer waiting says what might be true")
    func alreadyConfirmedUserIsToldSo() async throws {
        let harness = try makeHarness()
        let model = await signedUpModel(harness)
        await harness.client.failAccountOperations(
            with: AuthError.notAuthorized("User cannot be confirmed. Current status is CONFIRMED", "Check", nil)
        )
        typeCode(model)

        await model._confirmEmail()

        #expect(model.toastMessage?.contains("may already be verified") == true)
        #expect(model.hasPendingVerification)
    }
}

@Suite("Pending verification store")
@MainActor
struct PendingVerificationStoreTests {
    private func makeStore() throws -> UserDefaultsPendingVerificationStore {
        UserDefaultsPendingVerificationStore(
            defaults: try #require(UserDefaults(suiteName: "test.authkit.pending.\(UUID().uuidString)"))
        )
    }

    @Test("it round-trips one account, and clearing leaves nothing")
    func roundTrip() throws {
        let store = try makeStore()
        #expect(store.load() == nil)
        let latest = PendingVerification(username: "app-b", email: "b@example.com")
        store.save(PendingVerification(username: "app-a", email: "a@example.com"))
        store.save(latest)
        #expect(store.load() == latest)
        store.clear()
        #expect(store.load() == nil)
    }

    @Test("an empty stored value is no pending verification")
    func emptyIsNothingPending() throws {
        let store = try makeStore()
        store.save(PendingVerification(username: "", email: ""))
        #expect(store.load() == nil)
    }

    @Test("a record from an earlier build, which stored only what was typed, still opens the code screen")
    func recordWithoutAnEmail() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.authkit.pending.\(UUID().uuidString)"))
        defaults.set("webreader", forKey: UserDefaultsPendingVerificationStore.key)
        #expect(
            UserDefaultsPendingVerificationStore(defaults: defaults).load()
                == PendingVerification(username: "webreader", email: "webreader")
        )
    }
}
