@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

let subjectA = "cognito-subject-a"
let subjectB = "cognito-subject-b"

enum TestExpiryClaim: Sendable {
    case valid
    case missing
    case text
}

/// Mints a test id token the way Cognito does: `iat` is the minting instant on
/// the SERVER's clock and `exp` is `iat + expiresIn`.
///
/// `clockOffset` is server time minus device time, so `+7_200` models a device
/// clock running two hours BEHIND the server and `-7_200` one running two
/// hours AHEAD (both claims move together, exactly as a real mint would).
/// `includeIssuedAt: false` produces a token with no `iat` claim at all.
func makeIDToken(
    subject: String?,
    expiresIn: TimeInterval = 3_600,
    expiryClaim: TestExpiryClaim = .valid,
    clockOffset: TimeInterval = 0,
    includeIssuedAt: Bool = true
) -> String {
    let header = Data(#"{"alg":"none","typ":"JWT"}"#.utf8)
        .base64URLEncodedString()
    let mintedAt = Date().addingTimeInterval(clockOffset)
    var claims: [String: Any] = ["name": "Reader"]
    if includeIssuedAt { claims["iat"] = mintedAt.timeIntervalSince1970.rounded(.down) }
    switch expiryClaim {
    case .valid:
        claims["exp"] = mintedAt.addingTimeInterval(expiresIn).timeIntervalSince1970
    case .missing:
        break
    case .text:
        claims["exp"] = "later"
    }
    if let subject { claims["sub"] = subject }
    let payload = (try? JSONSerialization.data(withJSONObject: claims))?
        .base64URLEncodedString() ?? ""
    return "\(header).\(payload).signature"
}

func makeSessionTokens(
    subject: String? = subjectA,
    expiresIn: TimeInterval = 3_600,
    marker: String = "a",
    expiryClaim: TestExpiryClaim = .valid,
    clockOffset: TimeInterval = 0
) -> StoredTokens {
    StoredTokens(
        idToken: makeIDToken(
            subject: subject,
            expiresIn: expiresIn,
            expiryClaim: expiryClaim,
            clockOffset: clockOffset
        ),
        accessToken: "access-\(marker)",
        refreshToken: "refresh-\(marker)",
        // `StoredTokens.expiresAt` is the JWT `exp` (CognitoSessionClient.swift),
        // so it carries the same server-clock offset.
        expiresAt: Date().addingTimeInterval(clockOffset + expiresIn)
    )
}

/// Amplify's offline token failure, byte for byte the shape
/// `AuthCognitoSignedInSessionHelper.makeOfflineSignedInSession()` puts in
/// `cognitoTokensResult` (amplify-swift 2.58.4,
/// `AWSCognitoAuthPlugin/Support/Helpers/AuthCognitoSignedInSessionHelper.swift:25-29`):
/// `AuthError.service(…, …, AWSCognitoAuthError.network)`.
/// `AmplifyCognitoSessionClient.fetchSession` rethrows it from
/// `provider.getCognitoTokens().get()`.
func amplifyOfflineTokensError() -> AuthError {
    AuthError.service(
        // AuthPluginErrorConstants.swift:126-129 (cognitoTokenOfflineError).
        "A network error occured while trying to fetch AWS Cognito Tokens",
        "Try again with exponential backoff",
        AWSCognitoAuthError.network
    )
}

/// Amplify's revoked/expired refresh-token shape
/// (`makeExpiredSignedInSession`, the same helper file `:40-58`, reached from
/// `FetchAuthSessionOperationHelper.swift:141-146`).
func amplifySessionExpiredError() -> AuthError {
    // AuthPluginErrorConstants.swift:156-159 (cognitoTokensSessionExpiredError).
    AuthError.sessionExpired(
        "Session expired could not fetch cognito tokens",
        "Invoke Auth.signIn to re-authenticate the user",
        nil
    )
}

func makeIdentity(_ subject: String = subjectA) throws -> SessionIdentity {
    try #require(SessionIdentity(
        subject: subject,
        username: "reader",
        email: nil,
        source: .cognitoUserPool
    ))
}

func makeAuthConfig() -> AppConfig {
    AppConfig(
        apiBaseURL: "https://api.chapterflow.test",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_test",
        cognitoClientID: "test-client"
    )
}

@MainActor
func waitForRefreshWaiters(_ count: Int, on session: SessionManager) async {
    for _ in 0..<200 {
        if session.refreshWaiterCount >= count { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for \(count) refresh waiter(s)")
}

@MainActor
func waitForStepUpWaiters(_ count: Int, on session: SessionManager) async {
    for _ in 0..<200 {
        if session.stepUpWaiterCount >= count { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for \(count) step-up waiter(s)")
}

actor ScriptedCognitoSessionClient: CognitoSessionClient {
    private var session: CognitoSessionSnapshot
    private let signInSession: CognitoSessionSnapshot?
    private var user: CognitoUserSnapshot
    private var signInOutcome: CognitoSignInOutcome
    private var signOutOutcome: CognitoSignOutOutcome
    private var shouldSuspendSignIn: Bool
    private var shouldSuspendRefresh: Bool
    /// Off by default, so every existing caller keeps the immediate answer it
    /// has always got from a non-forced `fetchSession`.
    private var shouldSuspendFetch = false
    private var fetchContinuations: [CheckedContinuation<CognitoSessionSnapshot, Error>] = []
    private var signInContinuations: [CheckedContinuation<CognitoSignInOutcome, Error>] = []
    private var signInStartWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var refreshContinuations: [CheckedContinuation<CognitoSessionSnapshot, Error>] = []
    private var refreshStartWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    private(set) var signInCallCount = 0
    private(set) var refreshCallCount = 0
    private(set) var fetchCallCount = 0
    private(set) var currentUserCallCount = 0
    private(set) var signOutCallCount = 0

    var totalSessionCallCount: Int {
        signInCallCount + fetchCallCount + currentUserCallCount + signOutCallCount
    }

    init(
        session: CognitoSessionSnapshot,
        user: CognitoUserSnapshot,
        suspendSignIn: Bool = false,
        signInSession: CognitoSessionSnapshot? = nil,
        suspendRefresh: Bool = false,
        signInOutcome: CognitoSignInOutcome = .signedIn,
        signOutOutcome: CognitoSignOutOutcome = .signedOutLocally
    ) {
        self.session = session
        self.signInSession = signInSession
        self.user = user
        self.shouldSuspendSignIn = suspendSignIn
        self.shouldSuspendRefresh = suspendRefresh
        self.signInOutcome = signInOutcome
        self.signOutOutcome = signOutOutcome
    }

    func signIn(username: String, password: String) async throws -> CognitoSignInOutcome {
        signInCallCount += 1
        signInPasswords.append(password)
        if let signInFailure { throw signInFailure }
        let ready = signInStartWaiters.filter { $0.0 <= signInCallCount }
        signInStartWaiters.removeAll { $0.0 <= signInCallCount }
        ready.forEach { $0.1.resume() }
        guard shouldSuspendSignIn else { return signInOutcome }
        return try await withCheckedThrowingContinuation { continuation in
            signInContinuations.append(continuation)
        }
    }

    func fetchSession(forceRefresh: Bool) async throws -> CognitoSessionSnapshot {
        fetchCallCount += 1
        guard forceRefresh else {
            if let fetchFailure, !shouldSuspendFetch { throw fetchFailure }
            guard shouldSuspendFetch else { return session }
            // The cancellation handler is what makes a SUPERSEDED restoration
            // observable at all. A checked continuation does not answer
            // cancellation — it stays parked until someone resumes it — so
            // without this the only evidence of a cancel would be its
            // downstream effect, which the generation guards also produce.
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    fetchContinuations.append(continuation)
                }
            } onCancel: {
                Task { await self.noteFetchCancellation() }
            }
        }
        refreshCallCount += 1
        let ready = refreshStartWaiters.filter { $0.0 <= refreshCallCount }
        refreshStartWaiters.removeAll { $0.0 <= refreshCallCount }
        ready.forEach { $0.1.resume() }
        if let refreshFailure, !shouldSuspendRefresh { throw refreshFailure }
        guard shouldSuspendRefresh else { return session }
        return try await withCheckedThrowingContinuation { continuation in
            refreshContinuations.append(continuation)
        }
    }

    func currentUser() async throws -> CognitoUserSnapshot {
        currentUserCallCount += 1
        if let currentUserFailure { throw currentUserFailure }
        return user
    }

    // MARK: Account operations (W5-SIGNIN-ACCOUNT ERRMAP, VERIFY)

    /// The answer `signUp` gives once it stops failing.
    private var signUpStep: SignUpStep = .confirmationRequired
    /// When set, `signUp`, `confirmSignUp`, `resendCode`, `resetPassword` and
    /// `confirmResetPassword` throw this, exactly as the Amplify client rethrows.
    private var accountOperationFailure: Error?
    /// When set, `signIn` throws this.
    private var signInFailure: Error?

    private(set) var signInPasswords: [String] = []
    private(set) var signUpUsernames: [String] = []
    private(set) var confirmedUsernames: [String] = []
    private(set) var resentUsernames: [String] = []
    private(set) var resetUsernames: [String] = []
    private(set) var confirmedResetUsernames: [String] = []

    var accountOperationCallCount: Int {
        signUpUsernames.count + confirmedUsernames.count + resentUsernames.count
            + resetUsernames.count + confirmedResetUsernames.count
    }

    func signUp(username: String, password: String, email: String, name: String?) async throws -> SignUpStep {
        signUpUsernames.append(username)
        if let accountOperationFailure { throw accountOperationFailure }
        return signUpStep
    }

    func confirmSignUp(username: String, code: String) async throws {
        confirmedUsernames.append(username)
        if let accountOperationFailure { throw accountOperationFailure }
    }

    func resendCode(username: String) async throws {
        resentUsernames.append(username)
        if let accountOperationFailure { throw accountOperationFailure }
    }

    func resetPassword(username: String) async throws {
        resetUsernames.append(username)
        if let accountOperationFailure { throw accountOperationFailure }
    }

    func confirmResetPassword(username: String, newPassword: String, code: String) async throws {
        confirmedResetUsernames.append(username)
        if let accountOperationFailure { throw accountOperationFailure }
    }

    func answerSignUp(with step: SignUpStep) {
        signUpStep = step
    }

    func failAccountOperations(with error: Error?) {
        accountOperationFailure = error
    }

    func failSignIns(with error: Error?) {
        signInFailure = error
    }

    func answerSignIn(with outcome: CognitoSignInOutcome) {
        signInOutcome = outcome
    }

    // MARK: Hosted UI (W5-SIGNIN-ACCOUNT FEDERATED)

    /// What the next `signInWithHostedUI` answers. A `.signedIn` answer also
    /// installs `signInSession`, as a real sign-in installs its tokens.
    private var hostedUIAnswer: Result<CognitoHostedUISignInOutcome, Error> = .success(.signedIn)
    private(set) var hostedUIProviders: [ChapterFlowAuthProvider] = []

    func signInWithHostedUI(_ provider: ChapterFlowAuthProvider) async throws -> CognitoHostedUISignInOutcome {
        hostedUIProviders.append(provider)
        if case .success(.signedIn) = hostedUIAnswer, let signInSession {
            session = signInSession
        }
        return try hostedUIAnswer.get()
    }

    func answerHostedUI(with answer: Result<CognitoHostedUISignInOutcome, Error>) {
        hostedUIAnswer = answer
    }

    // MARK: Scripted failures (W4-SESSION-NETWORK)

    /// When set, every NON-forced `fetchSession` (restoration) that is not
    /// held by ``suspendFetches()`` throws this, exactly as
    /// `AmplifyCognitoSessionClient.fetchSession` rethrows Amplify's
    /// `getCognitoTokens()` failure.
    private var fetchFailure: Error?
    /// When set, every FORCED `fetchSession` (refresh) that is not held by
    /// `suspendRefresh` throws this.
    private var refreshFailure: Error?
    /// When set, `currentUser()` throws this instead of answering locally.
    private var currentUserFailure: Error?

    func failFetches(with error: Error?) {
        fetchFailure = error
    }

    func failRefreshes(with error: Error?) {
        refreshFailure = error
    }

    func failCurrentUser(with error: Error?) {
        currentUserFailure = error
    }

    /// Holds every FORCED `fetchSession` on a continuation until
    /// ``releaseRefresh(with:)``.
    func suspendRefreshes() {
        shouldSuspendRefresh = true
    }

    var heldRefreshCount: Int { refreshContinuations.count }

    func signOut() async -> CognitoSignOutOutcome {
        signOutCallCount += 1
        if signOutOutcome == .signedOutLocally {
            session = CognitoSessionSnapshot(isSignedIn: false, tokens: nil)
        }
        return signOutOutcome
    }

    func setSession(_ session: CognitoSessionSnapshot) {
        self.session = session
    }

    func setUser(_ user: CognitoUserSnapshot) {
        self.user = user
    }

    func waitForSignInCallCount(_ count: Int) async {
        guard signInCallCount < count else { return }
        await withCheckedContinuation { continuation in
            signInStartWaiters.append((count, continuation))
        }
    }

    func releaseSignIn(with result: Result<CognitoSignInOutcome, Error>) {
        shouldSuspendSignIn = false
        if case .success(.signedIn) = result, let signInSession {
            session = signInSession
        }
        let continuations = signInContinuations
        signInContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(with: result)
        }
    }

    /// Holds every non-forced `fetchSession` — the restoration path — on a
    /// continuation, so a test can start one restoration, start a second while
    /// the first is still in flight, and then decide the order in which they
    /// come back.
    func suspendFetches() {
        shouldSuspendFetch = true
    }

    /// Suspends until `count` fetches have arrived, or GIVES UP and records the
    /// failure.
    ///
    /// Bounded on purpose, unlike the sign-in and refresh waiters above: a held
    /// fetch is released by another task in the same test, so a continuation
    /// nobody ever resumes would park the whole run — and `.timeLimit` cannot
    /// rescue a wait that does not answer cancellation.
    func waitForFetchCallCount(_ count: Int) async {
        for _ in 0..<4_000 { // 20 s: a stalled main actor must not read as "never"
            if fetchCallCount >= count { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for \(count) fetch(es); saw \(fetchCallCount)")
    }

    /// Resumes ONE held fetch, identified by the order it arrived in, leaving
    /// the rest suspended. Ordering is the whole point: a supersession test has
    /// to be able to answer the SECOND restoration first.
    func releaseFetch(at index: Int, with result: Result<CognitoSessionSnapshot, Error>) {
        guard fetchContinuations.indices.contains(index) else {
            Issue.record("No held fetch at index \(index); \(fetchContinuations.count) held")
            return
        }
        fetchContinuations.remove(at: index).resume(with: result)
    }

    var heldFetchCount: Int { fetchContinuations.count }

    /// Recorded by the cancellation handler above, one per held fetch whose
    /// task was cancelled while it was still suspended.
    private(set) var observedFetchCancellations = 0

    func noteFetchCancellation() {
        observedFetchCancellations += 1
    }

    /// Suspends until `count` held fetches have OBSERVED cancellation, or gives
    /// up and records the failure.
    ///
    /// Bounded for the same reason as `waitForFetchCallCount`, plus one of its
    /// own: the handler reports through a `Task` hop, so "not yet" and "never"
    /// look identical at any single instant. Polling with a deadline tells them
    /// apart without parking the run.
    func waitForFetchCancellationCount(_ count: Int) async {
        for _ in 0..<4_000 { // 20 s: a stalled main actor must not read as "never"
            if observedFetchCancellations >= count { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record(
            "Timed out waiting for \(count) fetch cancellation(s); saw \(observedFetchCancellations)"
        )
    }

    func waitForRefreshCallCount(_ count: Int) async {
        guard refreshCallCount < count else { return }
        await withCheckedContinuation { continuation in
            refreshStartWaiters.append((count, continuation))
        }
    }

    /// The bounded form: suspends until `count` refreshes have started, or gives
    /// up after `timeout` and records the failure, so a regression that never
    /// refreshes fails the test instead of parking the run.
    func waitForRefreshCallCount(_ count: Int, within timeout: Duration) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while refreshCallCount < count {
            guard clock.now < deadline else {
                Issue.record("Timed out after \(timeout) waiting for \(count) refresh call(s); saw \(refreshCallCount)")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func releaseRefresh(with result: Result<CognitoSessionSnapshot, Error>) {
        shouldSuspendRefresh = false
        let continuations = refreshContinuations
        refreshContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(with: result)
        }
    }
}

final class ThrowingLoadTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: StoredTokens?
    private var loadFailures: Int

    init(tokens: StoredTokens?, loadFailures: Int) {
        self.tokens = tokens
        self.loadFailures = loadFailures
    }

    func save(_ tokens: StoredTokens) throws {
        lock.withLock { self.tokens = tokens }
    }

    func load() throws -> StoredTokens? {
        try lock.withLock {
            if loadFailures > 0 {
                loadFailures -= 1
                throw PersistenceError.invalidTokenData
            }
            return tokens
        }
    }

    func delete() throws {
        lock.withLock { tokens = nil }
    }

    var snapshot: StoredTokens? {
        lock.withLock { tokens }
    }
}

/// A `TokenRefreshing` double whose `performRefresh()` blocks on a continuation
/// gate, so a test can hold a refresh mid-flight, mutate session state, and then
/// release it deterministically — no sleeps, no polling.
actor GatedTokenRefresher: TokenRefreshing {
    private let tokens: StoredTokens
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var performCallCount = 0

    init(tokens: StoredTokens) {
        self.tokens = tokens
    }

    func performRefresh() async throws -> StoredTokens {
        performCallCount += 1
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !released {
            await withCheckedContinuation { continuation in
                gate = continuation
            }
        }
        return tokens
    }

    /// Suspends until `performRefresh()` has actually begun.
    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    /// Releases the gate so the in-flight `performRefresh()` can complete.
    func release() {
        released = true
        gate?.resume()
        gate = nil
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
