@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// FEDERATED invariants 7, 8 and 10: a hosted-UI sign-in commits only through
/// `SessionManager`, the one session authority, and only a verified session
/// whose token subject is the current user's.
@Suite("Federated sign-in")
@MainActor
struct FederatedSignInTests {
    private struct Harness {
        let client: ScriptedCognitoSessionClient
        let store: SaveCountingTokenStore
        let service: AuthService
        let session: SessionManager
    }

    private func makeHarness(
        tokens: StoredTokens? = makeSessionTokens(),
        user: String = subjectA,
        config: AppConfig = makeFederatedConfig()
    ) -> Harness {
        let client = ScriptedCognitoSessionClient(
            session: .init(isSignedIn: false, tokens: nil),
            user: .init(userId: user, username: "Google_1234567890", email: nil),
            signInSession: .init(isSignedIn: true, tokens: tokens)
        )
        let store = SaveCountingTokenStore()
        let service = AuthService(config: config, tokenStore: store, sessionClient: client)
        return Harness(client: client, store: store, service: service, session: SessionManager(authService: service))
    }

    private func makeModel(_ harness: Harness, pending: UserDefaultsPendingVerificationStore) -> AuthFlowModel {
        AuthFlowModel(
            authService: harness.service,
            sessionManager: harness.session,
            lifecycleNoticeStore: NoopAccountLifecycleNoticeStore(),
            pendingVerificationStore: pending
        )
    }

    private func makePendingStore() throws -> UserDefaultsPendingVerificationStore {
        UserDefaultsPendingVerificationStore(
            defaults: try #require(UserDefaults(suiteName: "test.authkit.federated.\(UUID().uuidString)"))
        )
    }

    @Test("a hosted-UI sign-in commits only a verified session whose subject matches")
    func hostedUISignInCommitsOnlyVerifiedMatchingSubject() async throws {
        // A matching subject: signed in as that subject, mirror written once.
        let tokens = makeSessionTokens()
        let matching = makeHarness(tokens: tokens)
        #expect(try await matching.session.signIn(with: .google))
        let identity = try #require(matching.session.currentIdentity)
        #expect(identity.subject == subjectA)
        #expect(matching.session.authState == .signedIn(identity))
        #expect(matching.store.saveCount == 1)
        #expect(try matching.store.load() == tokens)
        #expect(await matching.client.hostedUIProviders == [.google])

        // The current user names another subject than the token: signed out,
        // empty mirror, Amplify cleared.
        let mismatched = makeHarness(user: subjectB)
        expectUnauthenticated(await #expect(throws: AppError.self) { try await mismatched.session.signIn(with: .apple) })
        #expect(mismatched.session.authState == .signedOut)
        #expect(mismatched.session.currentIdentity == nil)
        #expect(mismatched.store.saveCount == 0)
        #expect(try mismatched.store.load() == nil)
        #expect(await mismatched.client.signOutCallCount == 1)
    }

    @Test("missing tokens or a result that is not signed in leave the app signed out with an empty mirror")
    func unprovenSessionsNeverCommit() async throws {
        let noTokens = makeHarness(tokens: nil)
        expectUnauthenticated(await #expect(throws: AppError.self) { try await noTokens.session.signIn(with: .apple) })
        #expect(noTokens.session.authState == .signedOut)
        #expect(noTokens.store.saveCount == 0)

        let notSignedIn = makeHarness()
        await notSignedIn.client.answerHostedUI(with: .success(.notSignedIn))
        await #expect(throws: (any Error).self) { try await notSignedIn.session.signIn(with: .apple) }
        #expect(notSignedIn.session.authState == .signedOut)
        #expect(notSignedIn.store.saveCount == 0)
        #expect(try notSignedIn.store.load() == nil)
    }

    @Test("closing the web sheet is not an error: no toast, still signed out, nothing written", arguments: [
        Result<CognitoHostedUISignInOutcome, Error>.success(.cancelled),
        .failure(AuthError.service("The user cancelled the sign in.", "", AWSCognitoAuthError.userCancelled)),
    ])
    func cancelledSheetShowsNothing(_ answer: Result<CognitoHostedUISignInOutcome, Error>) async throws {
        let harness = makeHarness()
        await harness.client.answerHostedUI(with: answer)
        let model = makeModel(harness, pending: try makePendingStore())

        await model._federatedSignIn(.apple)

        #expect(model.toastMessage == nil)
        #expect(harness.session.authState == .signedOut)
        #expect(harness.store.saveCount == 0)
        #expect(await harness.client.signOutCallCount == 0, "a cancel ends nothing: there was nothing to end")
        #expect(await harness.client.hostedUIProviders == [.apple])
    }

    @Test("a sheet that fails to load says so, not the generic sentence")
    func errorLoadingUIHasItsOwnMessage() async throws {
        let harness = makeHarness()
        await harness.client.answerHostedUI(with: .failure(
            AuthError.service("Unable to start ASWebAuthenticationSession", "", AWSCognitoAuthError.errorLoadingUI)
        ))
        let model = makeModel(harness, pending: try makePendingStore())

        await model._federatedSignIn(.google)

        let toast = try #require(model.toastMessage)
        #expect(toast == AppError.server(
            code: "hosted_ui_unavailable",
            message: String(localized: "We couldn't open the sign-in page. Please try again."),
            requestId: nil
        ).errorDescription)
        #expect(toast != AppError.authServiceFailure.errorDescription)
        #expect(model.toastIsError)
        #expect(harness.session.authState == .signedOut)
    }

    @Test("a federated sign-in while signed in is refused and never reaches the hosted UI")
    func signInWhileSignedInIsRefused() async throws {
        let harness = makeHarness()
        try await harness.session.signIn(with: .apple)
        let identity = try #require(harness.session.currentIdentity)

        expectUnauthenticated(await #expect(throws: AppError.self) { try await harness.session.signIn(with: .google) })

        #expect(harness.session.authState == .signedIn(identity))
        #expect(await harness.client.hostedUIProviders == [.apple])
        #expect(harness.store.saveCount == 1)
    }

    @Test("a federated sign-in as the pending address clears the pending verification")
    func federatedSignInClearsMatchingPendingVerification() async throws {
        let harness = makeHarness(tokens: makeSessionTokens(email: "reader@example.com"))
        let pending = try makePendingStore()
        pending.save(PendingVerification(username: "app-1", email: "Reader@Example.com"))
        let model = makeModel(harness, pending: pending)
        #expect(model.hasPendingVerification)

        await model._federatedSignIn(.apple)

        #expect(harness.session.currentIdentity?.email == "reader@example.com")
        #expect(!model.hasPendingVerification)
        #expect(pending.load() == nil)
    }

    @Test("a federated sign-in as someone else keeps the pending verification")
    func federatedSignInKeepsOtherPendingVerification() async throws {
        let harness = makeHarness(tokens: makeSessionTokens(email: "someone@example.com"))
        let pending = try makePendingStore()
        pending.save(PendingVerification(username: "app-1", email: "reader@example.com"))
        let model = makeModel(harness, pending: pending)

        await model._federatedSignIn(.google)

        #expect(harness.session.currentIdentity != nil)
        #expect(model.hasPendingVerification)
        #expect(pending.load()?.email == "reader@example.com")
    }

    // MARK: Terms and Conduct (V5-23, red-team target W)

    @Test("the provider buttons carry the Terms and Conduct agreement")
    func providerButtonsCarryTheAgreement() throws {
        // The copy: one localizable line, both links resolved from ChapterFlowWebLinks.
        let text = AuthAgreementCopy.text
        let links = text.runs.compactMap { run in run.link.map { (String(text[run.range].characters), $0) } }
        #expect(links.map(\.0) == ["Terms of Service", "Code of Conduct"])
        #expect(links.map(\.1) == [ChapterFlowWebLinks.terms, ChapterFlowWebLinks.conduct])

        // The screens: `FederatedSignInButtons` and `SignUpView` are iOS-only, so
        // their bodies are read as source. Each scan must find what it reads, so
        // a moved or renamed type fails here rather than matching nothing.
        let buttons = try authKitSource("FederatedProvider.swift")
        let start = try #require(buttons.range(of: "struct FederatedSignInButtons: View"), "FederatedSignInButtons moved")
        let end = try #require(buttons.range(of: "private struct FederatedProviderButton"), "the button type moved")
        let buttonsBody = buttons[start.upperBound..<end.lowerBound]
        let drawn = try #require(buttonsBody.range(of: "if !providers.isEmpty {"), "the provider guard moved")
        #expect(buttonsBody[drawn.upperBound...].contains("AuthAgreementLine()"), "drawn whenever a provider is drawn")

        let signUp = try authKitSource("SignUpView.swift")
        let line = try #require(signUp.range(of: "AuthAgreementLine()"), "sign-up shows no agreement line")
        let createAccount = try #require(signUp.range(of: "CFPrimaryButton(\"Create Account\""), "Create Account moved")
        #expect(line.lowerBound < createAccount.lowerBound, "the line sits by Create Account, before it")
    }

    @Test("a first federated sign-in records nothing and leaves onboarding to the first-run gate")
    func federatedSignInRecordsNothing() async throws {
        let harness = makeHarness()
        let model = makeModel(harness, pending: try makePendingStore())
        await model._federatedSignIn(.apple)
        #expect(harness.session.currentIdentity?.subject == subjectA, "the sign-in itself succeeds")
        #expect(await harness.client.hostedUIProviders == [.apple])

        // Neither sign-in path, nor anything else in AuthKit, records terms or
        // touches onboarding: the first-run gate reads the server, not the path.
        let sources = try authKitSources()
        #expect(sources.count >= 20, "scanned \(sources.count) AuthKit sources")
        let sessionManager = try #require(sources["SessionManager.swift"])
        let flowModel = try #require(sources["AuthFlowModel.swift"])
        #expect(sessionManager.contains("func signIn(with provider: AuthProvider)"), "the scan reads SessionManager.signIn(with:)")
        #expect(flowModel.contains("func _federatedSignIn("), "the scan reads AuthFlowModel._federatedSignIn")
        let forbidden = [
            "/book/me/terms", "getTermsStatus", "postTermsAcceptance", "TermsAcceptance", "acceptTerms",
            "/book/me/onboarding", "postOnboardingComplete", "postOnboardingProgress", "onboardingCompleted",
        ]
        for (file, text) in sources.sorted(by: { $0.key < $1.key }) {
            for token in forbidden {
                #expect(!text.contains(token), "\(file) mentions \(token)")
            }
        }
    }

    @Test("an offered provider is the only one the screens draw")
    func modelDrawsTheOfferedProviders() throws {
        let harness = makeHarness(config: makeFederatedConfig(providers: "SignInWithApple"))
        #expect(makeModel(harness, pending: try makePendingStore()).federatedProviders == [.apple])
        let unconfigured = makeHarness(config: makeAuthConfig())
        #expect(makeModel(unconfigured, pending: try makePendingStore()).federatedProviders.isEmpty)
    }
}

/// AuthKit's own sources, read from the repository this test file sits in.
private func authKitSourceDirectory() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // AuthKitTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // AuthKit
        .appendingPathComponent("Sources/AuthKit")
}

private func authKitSource(_ name: String) throws -> String {
    try String(contentsOf: authKitSourceDirectory().appendingPathComponent(name), encoding: .utf8)
}

private func authKitSources() throws -> [String: String] {
    let names = try FileManager.default.contentsOfDirectory(atPath: authKitSourceDirectory().path)
    var sources: [String: String] = [:]
    for name in names where name.hasSuffix(".swift") {
        sources[name] = try authKitSource(name)
    }
    return sources
}

private func expectUnauthenticated(_ error: AppError?, sourceLocation: SourceLocation = #_sourceLocation) {
    guard case .unauthenticated = error else {
        Issue.record("expected AppError.unauthenticated, got \(String(describing: error))", sourceLocation: sourceLocation)
        return
    }
}

/// Tokens whose id token also carries an `email` claim, as a federated
/// Cognito id token does.
private func makeSessionTokens(email: String) -> StoredTokens {
    let base = makeSessionTokens()
    let parts = base.idToken.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    var claims = (try? JSONSerialization.jsonObject(with: Data(base64Encoded: payload) ?? Data()) as? [String: Any]) ?? [:]
    claims["email"] = email
    let encoded = (try? JSONSerialization.data(withJSONObject: claims))?.base64URLEncodedString() ?? ""
    return StoredTokens(
        idToken: "\(parts[0]).\(encoded).\(parts[2])",
        accessToken: base.accessToken,
        refreshToken: base.refreshToken,
        expiresAt: base.expiresAt
    )
}

/// A token store that counts saves.
final class SaveCountingTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: StoredTokens?
    private var saves = 0

    var saveCount: Int { lock.withLock { saves } }

    func save(_ tokens: StoredTokens) throws {
        lock.withLock {
            self.tokens = tokens
            saves += 1
        }
    }

    func load() throws -> StoredTokens? {
        lock.withLock { tokens }
    }

    func delete() throws {
        lock.withLock { tokens = nil }
    }
}
