@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// Creating an account against a pool shaped like the live one: email is an
/// ALIAS, so Cognito refuses a username that looks like an email address, and
/// an email names an account only once its code has been entered.
///
/// `ScriptedCognitoSessionClient` answers whatever it is told to. This client
/// keeps accounts and applies those rules, so a flow the live pool would refuse
/// fails here too.
private actor EmailAliasPoolClient: CognitoSessionClient {
    struct Account {
        let email: String
        let password: String
        let name: String
        var isConfirmed: Bool
    }

    private(set) var accounts: [String: Account] = [:]
    private(set) var signInUsernames: [String] = []
    private(set) var resentUsernames: [String] = []
    private(set) var resetUsernames: [String] = []
    private var signInFailure: Error?
    private var losesNextSignUpAnswer = false
    private var unknownLoginAnswer = UnknownLogin.wrongPassword

    /// What a login that names no account is answered with. The pool's client
    /// can be set to either, and the app must not depend on which.
    enum UnknownLogin: String, CaseIterable { case wrongPassword, noSuchUser }

    func answerUnknownLogins(with answer: UnknownLogin) { unknownLoginAnswer = answer }
    func loseNextSignUpAnswer() { losesNextSignUpAnswer = true }

    /// The code reached the pool, and the pool's answer never reached the app.
    func confirmEveryAccount() {
        for username in accounts.keys { accounts[username]?.isConfirmed = true }
    }

    func addConfirmedAccount(username: String, email: String, password: String) {
        accounts[username] = Account(email: email, password: password, name: "Web Reader", isConfirmed: true)
    }

    func failSignIns(with error: Error?) { signInFailure = error }

    /// A username, or the email of a CONFIRMED account.
    private func username(for login: String) -> String? {
        if accounts[login] != nil { return login }
        return accounts.first { $0.value.isConfirmed && $0.value.email.lowercased() == login.lowercased() }?.key
    }

    private func refusal(_ error: AWSCognitoAuthError) -> AuthError {
        .service("Cognito rejected the request", "Retry the operation", error)
    }

    func signUp(username: String, password: String, email: String, name: String?) async throws -> SignUpStep {
        guard !username.contains("@"), let name, !name.isEmpty else { throw refusal(.invalidParameter) }
        guard accounts[username] == nil else { throw refusal(.usernameExists) }
        accounts[username] = Account(email: email, password: password, name: name, isConfirmed: false)
        if losesNextSignUpAnswer {
            // The SDK repeats the request when its answer is lost.
            losesNextSignUpAnswer = false
            throw refusal(.usernameExists)
        }
        return .confirmationRequired
    }

    func confirmSignUp(username: String, code: String) async throws {
        guard let account = accounts[username] else { throw refusal(.userNotFound) }
        guard self.username(for: account.email) == nil else { throw refusal(.aliasExists) }
        accounts[username]?.isConfirmed = true
    }

    func resendCode(username: String) async throws {
        guard let account = accounts[username] else { throw refusal(.userNotFound) }
        guard !account.isConfirmed else { throw refusal(.invalidParameter) }
        resentUsernames.append(username)
    }

    func signIn(username login: String, password: String) async throws -> CognitoSignInOutcome {
        signInUsernames.append(login)
        if let signInFailure { throw signInFailure }
        guard let username = username(for: login), let account = accounts[username] else {
            if unknownLoginAnswer == .noSuchUser { throw refusal(.userNotFound) }
            throw AuthError.notAuthorized("Incorrect username or password.", "Check", nil)
        }
        guard account.password == password else {
            throw AuthError.notAuthorized("Incorrect username or password.", "Check", nil)
        }
        return account.isConfirmed ? .signedIn : .confirmSignUp
    }

    func fetchSession(forceRefresh: Bool) async throws -> CognitoSessionSnapshot {
        .init(isSignedIn: true, tokens: makeSessionTokens())
    }

    func currentUser() async throws -> CognitoUserSnapshot {
        .init(userId: subjectA, username: "app-reader", email: nil)
    }

    func signOut() async -> CognitoSignOutOutcome { .signedOutLocally }
    func signInWithHostedUI(_ provider: ChapterFlowAuthProvider) async throws -> CognitoHostedUISignInOutcome { .cancelled }
    func resetPassword(username: String) async throws { resetUsernames.append(username) }
    func confirmResetPassword(username: String, newPassword: String, code: String) async throws {}
}

@Suite("Creating an account where email is an alias")
@MainActor
struct EmailAliasSignUpTests {
    private let email = "reader@example.com"
    private let password = "Correct-horse-1"

    @MainActor
    private struct Harness {
        let client = EmailAliasPoolClient()
        let session: SessionManager
        let service: AuthService
        let defaults: UserDefaults

        init() throws {
            service = AuthService(config: makeAuthConfig(), tokenStore: InMemoryTokenStore(), sessionClient: client)
            session = SessionManager(authService: service)
            defaults = try #require(UserDefaults(suiteName: "test.authkit.alias.\(UUID().uuidString)"))
        }

        /// A second call is a relaunch: only what is stored on the device survives.
        func makeModel() -> AuthFlowModel {
            AuthFlowModel(
                authService: service,
                sessionManager: session,
                lifecycleNoticeStore: NoopAccountLifecycleNoticeStore(),
                pendingVerificationStore: UserDefaultsPendingVerificationStore(defaults: defaults)
            )
        }
    }

    private func signUp(_ harness: Harness, name: String = "Ada", password: String? = nil) async -> AuthFlowModel {
        let model = harness.makeModel()
        model.signUpName = name
        model.signUpEmail = email
        model.signUpPassword = password ?? self.password
        await model._signUp()
        return model
    }

    private func enterCode(_ model: AuthFlowModel) async {
        model.verifyCode = "123456"
        await model._confirmEmail()
    }

    private func logIn(_ model: AuthFlowModel, as login: String, password: String? = nil) async {
        model.logInEmail = login
        model.logInPassword = password ?? self.password
        await model._logIn()
    }

    @Test("a new account is created, confirmed and signed in, and only its email is shown")
    func newAccountReachesTheApp() async throws {
        let harness = try Harness()
        let model = await signUp(harness)

        #expect(model.toastMessage == nil)
        #expect(model.navigationPath == [.verifyEmail])
        #expect(model.pendingEmail == email)
        let account = try #require(await harness.client.accounts.first)
        #expect(!account.key.contains("@"))
        #expect(!account.key.contains("reader"))
        #expect(account.value.email == email)
        #expect(account.value.name == "Ada")

        await enterCode(model)

        #expect(harness.session.currentIdentity?.subject == subjectA)
        #expect(!model.hasPendingVerification)
    }

    @Test("an empty name is sent as the app's own fallback, never as the email", arguments: ["", "   "])
    func missingNameStillCreatesTheAccount(_ name: String) async throws {
        let harness = try Harness()
        let model = await signUp(harness, name: name)
        #expect(model.navigationPath == [.verifyEmail])
        #expect(await harness.client.accounts.values.first?.name == "Reader")
    }

    @Test("after a relaunch the code still confirms the account, and Log In offers the email")
    func codeAfterRelaunch() async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        let relaunched = harness.makeModel()
        #expect(relaunched.pendingEmail == email)
        relaunched.openPendingVerification()

        await enterCode(relaunched)

        #expect(relaunched.navigationPath == [.logIn])
        #expect(relaunched.logInEmail == email)
        await logIn(relaunched, as: email)
        #expect(harness.session.currentIdentity?.subject == subjectA)
    }

    @Test("Resend after a relaunch asks for the account and names the email")
    func resendAfterRelaunch() async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        let relaunched = harness.makeModel()

        await relaunched._resendCode()

        #expect(await harness.client.resentUsernames == Array(harness.client.accounts.keys))
        #expect(relaunched.toastMessage == "Code resent to \(email).")
    }

    @Test("logging in with the email before the code opens the code screen", arguments: ["reader@example.com", "Reader@Example.com"])
    func logInBeforeTheCode(_ typed: String) async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        let relaunched = harness.makeModel()

        await logIn(relaunched, as: typed)

        #expect(relaunched.navigationPath == [.verifyEmail])
        #expect(relaunched.pendingEmail == email)
        #expect(relaunched.toastIsError == false)
        await enterCode(relaunched)
        #expect(harness.session.currentIdentity?.subject == subjectA)
    }

    @Test("a wrong password before the code says so and keeps the account waiting", arguments: EmailAliasPoolClient.UnknownLogin.allCases)
    fileprivate func wrongPasswordBeforeTheCode(_ answer: EmailAliasPoolClient.UnknownLogin) async throws {
        let harness = try Harness()
        await harness.client.answerUnknownLogins(with: answer)
        _ = await signUp(harness)
        let relaunched = harness.makeModel()

        await logIn(relaunched, as: email, password: "wrong")

        #expect(relaunched.toastMessage == "The email or password is incorrect.")
        #expect(relaunched.pendingEmail == email)
        #expect(relaunched.navigationPath.isEmpty)
    }

    @Test("a sign-up whose answer was lost still leads to the code screen")
    func lostSignUpAnswer() async throws {
        let harness = try Harness()
        await harness.client.loseNextSignUpAnswer()
        let model = await signUp(harness)
        #expect(model.navigationPath == [.verifyEmail])
        await enterCode(model)
        #expect(harness.session.currentIdentity?.subject == subjectA)
    }

    @Test("Forgot Password for the waiting email opens the code screen, and for any other asks for a reset")
    func forgotPasswordBeforeTheCode() async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        let model = harness.makeModel()
        model.navigationPath = [.logIn, .forgotPassword]

        model.forgotEmail = "Reader@example.com "
        await model._requestPasswordReset()
        #expect(model.navigationPath == [.logIn, .forgotPassword, .verifyEmail])
        #expect(!model.isResetCodeSent)
        #expect(model.toastMessage == "Please verify your email before signing in.")
        #expect(await harness.client.resentUsernames.count == 1)
        #expect(await harness.client.resetUsernames.isEmpty)

        model.forgotEmail = "someone.else@example.com"
        await model._requestPasswordReset()
        #expect(model.isResetCodeSent)
        #expect(await harness.client.resetUsernames == ["someone.else@example.com"])
    }

    @Test("Forgot Password asks for a reset when the account was confirmed and only this device does not know")
    func forgotPasswordWithAnOutdatedRecord() async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        await harness.client.confirmEveryAccount()
        let model = harness.makeModel()
        #expect(model.hasPendingVerification)

        model.forgotEmail = email
        await model._requestPasswordReset()

        #expect(model.isResetCodeSent)
        #expect(model.navigationPath.isEmpty)
        #expect(await harness.client.resetUsernames == [email])
    }

    @Test("a web reader who signed up again by mistake still gets to a password reset")
    func forgotPasswordAfterAMistakenSignUp() async throws {
        let harness = try Harness()
        await harness.client.addConfirmedAccount(username: "webreader", email: email, password: "Web-password-1")
        let model = await signUp(harness)
        model.forgotEmail = email
        await model._requestPasswordReset()
        #expect(!model.isResetCodeSent)

        await enterCode(model)
        #expect(model.navigationPath == [.logIn])
        await model._requestPasswordReset()

        #expect(model.isResetCodeSent)
        #expect(await harness.client.resetUsernames == [email])
    }

    @Test("a space after a pasted email changes nothing")
    func pastedEmailWithASpace() async throws {
        #expect(AuthFlowModel.isValidEmail("reader@example.com "))
        let harness = try Harness()
        let model = harness.makeModel()
        model.signUpEmail = " reader@example.com "
        model.signUpPassword = password
        await model._signUp()
        #expect(model.pendingEmail == email)
        await enterCode(model)
        #expect(harness.session.currentIdentity?.subject == subjectA)

        let web = try Harness()
        await web.client.addConfirmedAccount(username: "webreader", email: email, password: password)
        await logIn(web.makeModel(), as: "reader@example.com ")
        #expect(web.session.currentIdentity?.subject == subjectA)
    }

    @Test("a code typed in another script's digits is sent as 0 to 9", arguments: ["123456", "۱۲۳۴۵۶", "١٢٣٤٥٦", "12 34-567"])
    func codeDigits(_ typed: String) {
        #expect(AuthFlowModel.codeDigits(in: typed) == "123456")
    }

    @Test("signing up again for the same unconfirmed email starts a new account")
    func signingUpAgain() async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        let second = await signUp(harness, password: "Another-horse-2")
        #expect(second.navigationPath == [.verifyEmail])
        #expect(await harness.client.accounts.count == 2)

        await enterCode(second)

        #expect(harness.session.currentIdentity?.subject == subjectA)
    }

    @Test("an email that already has an account leads to Log In, not to a dead code screen")
    func emailAlreadyRegistered() async throws {
        let harness = try Harness()
        await harness.client.addConfirmedAccount(username: "webreader", email: email, password: "Web-password-1")
        let model = await signUp(harness)
        #expect(model.navigationPath == [.verifyEmail])

        await enterCode(model)

        #expect(model.navigationPath == [.logIn])
        #expect(model.logInEmail == email)
        #expect(model.toastMessage == "An account with this email already exists.")
        #expect(!model.hasPendingVerification)
        #expect(!harness.makeModel().hasPendingVerification)
    }

    @Test("a web reader with another username logs in with the email, or with that username", arguments: ["reader@example.com", "webreader"])
    func webReaderLogsIn(_ typed: String) async throws {
        let harness = try Harness()
        await harness.client.addConfirmedAccount(username: "webreader", email: email, password: password)
        let model = harness.makeModel()

        await logIn(model, as: typed)

        #expect(harness.session.currentIdentity?.subject == subjectA)
        #expect(await harness.client.signInUsernames == [typed])
    }

    @Test("only a refused login for the waiting email is tried again")
    func onlyTheWaitingEmailIsTriedAgain() async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        let model = harness.makeModel()

        await logIn(model, as: "someone.else@example.com")
        #expect(await harness.client.signInUsernames == ["someone.else@example.com"])

        await harness.client.failSignIns(with: URLError(.notConnectedToInternet))
        await logIn(model, as: email)
        #expect(await harness.client.signInUsernames.count == 2)
        #expect(model.hasPendingVerification)
    }
}
