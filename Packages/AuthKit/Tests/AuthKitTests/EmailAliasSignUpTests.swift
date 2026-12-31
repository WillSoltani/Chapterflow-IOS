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
    private var signInFailure: Error?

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
        return .confirmationRequired
    }

    func confirmSignUp(username: String, code: String) async throws {
        guard let account = accounts[username] else { throw refusal(.userNotFound) }
        guard self.username(for: account.email) == nil else { throw refusal(.aliasExists) }
        accounts[username]?.isConfirmed = true
    }

    func resendCode(username: String) async throws {
        guard accounts[username] != nil else { throw refusal(.userNotFound) }
        resentUsernames.append(username)
    }

    func signIn(username login: String, password: String) async throws -> CognitoSignInOutcome {
        signInUsernames.append(login)
        if let signInFailure { throw signInFailure }
        guard let username = username(for: login), let account = accounts[username], account.password == password else {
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
    func resetPassword(username: String) async throws {}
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

    @Test("a wrong password before the code says so and keeps the account waiting")
    func wrongPasswordBeforeTheCode() async throws {
        let harness = try Harness()
        _ = await signUp(harness)
        let relaunched = harness.makeModel()

        await logIn(relaunched, as: email, password: "wrong")

        #expect(relaunched.toastMessage == "The email or password is incorrect.")
        #expect(relaunched.pendingEmail == email)
        #expect(relaunched.navigationPath.isEmpty)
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
