@preconcurrency import Amplify
@preconcurrency import AWSCognitoAuthPlugin
import CoreKit
import Foundation
import Persistence
import Testing
@testable import AuthKit

/// ERRMAP (CR2-networking-auth-core-02): every Cognito failure maps from the
/// typed `AWSCognitoAuthError` inside `AuthError.service`, never from text.
///
/// Each value is wrapped exactly as Amplify throws it
/// (`AWSCongnitoIdentityProvider+AuthErrorConvertible.swift`, amplify-swift
/// 2.58.4): prose in both strings, the type in the third slot. Amplify's
/// `errorDescription` for these cases is prose too
/// (`AWSCognitoAuthError.swift:115-140`), so no exception name ever reaches a
/// `localizedDescription`.
@Suite("Typed Cognito error mapping")
struct AuthErrorMappingTests {
    static let generic = "We couldn't complete sign-in. Please try again."

    struct Category: Sendable, CustomTestStringConvertible {
        let name: String
        let cognito: AWSCognitoAuthError
        let group: String
        let message: String
        var testDescription: String { name }
    }

    static let rateLimited = AppError.rateLimited(retryAfter: nil).errorDescription ?? ""

    /// The invariant-1 categories. The three rate-limit cases share a message;
    /// no other two categories may.
    static let categories: [Category] = [
        Category(
            name: "codeMismatch", cognito: .codeMismatch, group: "wrong code",
            message: "The verification code is incorrect. Please try again."
        ),
        Category(
            name: "codeExpired", cognito: .codeExpired, group: "expired code",
            message: "The verification code has expired. Please request a new one."
        ),
        Category(
            name: "usernameExists", cognito: .usernameExists, group: "account exists",
            message: "An account with this email already exists."
        ),
        Category(
            name: "invalidPassword", cognito: .invalidPassword, group: "password policy",
            message: "That password doesn't meet the rules. Try a longer one with a mix of letters, numbers and symbols."
        ),
        Category(
            name: "userNotConfirmed", cognito: .userNotConfirmed, group: "not confirmed",
            message: "Please verify your email before signing in."
        ),
        Category(
            name: "userNotFound", cognito: .userNotFound, group: "not found",
            message: "We couldn't find an account with this email."
        ),
        Category(name: "limitExceeded", cognito: .limitExceeded, group: "rate limited", message: rateLimited),
        Category(name: "requestLimitExceeded", cognito: .requestLimitExceeded, group: "rate limited", message: rateLimited),
        Category(
            name: "failedAttemptsLimitExceeded", cognito: .failedAttemptsLimitExceeded,
            group: "rate limited", message: rateLimited
        ),
    ]

    private func amplifyShape(_ cognito: AWSCognitoAuthError) -> AuthError {
        .service("Cognito rejected the request", "Retry the operation", cognito)
    }

    @Test("each typed Cognito case gets its own category's message", arguments: categories)
    func cognitoServiceErrorsMapByType(_ category: Category) {
        let mapped = mapAmplifyError(amplifyShape(category.cognito))
        #expect(mapped.errorDescription == category.message)
        #expect(mapped.errorDescription != Self.generic)
    }

    @Test("no two categories share a message")
    func categoriesAreDistinct() {
        var byMessage: [String: Set<String>] = [:]
        for category in Self.categories {
            let message = mapAmplifyError(amplifyShape(category.cognito)).errorDescription ?? ""
            byMessage[message, default: []].insert(category.group)
        }
        #expect(byMessage.count == Set(Self.categories.map(\.group)).count)
        #expect(byMessage.values.allSatisfy { $0.count == 1 })
    }

    @Test("a rate-limit case is typed as rate limited, not as prose")
    func rateLimitsAreTyped() {
        for cognito in [AWSCognitoAuthError.limitExceeded, .requestLimitExceeded, .failedAttemptsLimitExceeded] {
            #expect(mapAmplifyError(amplifyShape(cognito)).code == "rate_limited")
        }
    }

    @Test("an unrecognised Cognito case gets the generic sentence, and only then")
    func unrecognisedCaseIsGeneric() {
        #expect(mapAmplifyError(amplifyShape(.lambda)).errorDescription == Self.generic)
        #expect(mapAmplifyError(.service("Unknown", "Retry", nil)).errorDescription == Self.generic)
    }

    @Test("the type decides, whatever the service error's text says")
    func descriptionTextCannotDecide() {
        struct Prose: Error, LocalizedError {
            var errorDescription: String? { "CodeMismatchException UserNotFoundException" }
        }
        #expect(mapAmplifyError(.service("CodeMismatchException", "Retry", Prose())).errorDescription == Self.generic)
    }

    @Test("a typed cause nested in an Amplify error is still read by type")
    func nestedCauseIsRead() {
        let nested = AuthError.service("outer", "retry", amplifyShape(.codeExpired))
        #expect(mapAmplifyError(nested).errorDescription == "The verification code has expired. Please request a new one.")
    }

    @Test("the network shape is still offline before any Cognito case is read")
    func networkStaysOffline() {
        #expect(mapAmplifyError(amplifyShape(.network)).code == "offline")
    }

    // MARK: `.notAuthorized` means something else on each path

    @Test("wrong email or password is a sign-in message only")
    func notAuthorizedByPath() {
        let refused = AuthError.notAuthorized("User cannot be confirmed. Current status is CONFIRMED", "Check", nil)
        let wrongCredentials = "The email or password is incorrect."
        #expect(mapAuthRequestError(refused, path: .signIn).appErrorMessage == wrongCredentials)
        #expect(mapAuthRequestError(refused, path: .accountRequest).appErrorMessage == Self.generic)
        let confirm = mapAuthRequestError(refused, path: .confirmSignUp).appErrorMessage
        #expect(confirm != wrongCredentials)
        #expect(confirm?.contains("may already be verified") == true)
    }

    // MARK: Session paths keep the W4 semantics

    @Test(
        "no typed sign-in copy reaches refresh or restore, and none of it signs out",
        arguments: [AuthRequestPath.refresh, .restore]
    )
    func sessionPathsStayTransient(_ path: AuthRequestPath) {
        for category in Self.categories where category.group != "rate limited" {
            let mapped = mapAuthRequestError(amplifyShape(category.cognito), path: path)
            #expect((mapped as? AppError)?.code == "auth_service", "\(category.name)")
            #expect(SessionFailureClass(classifying: mapped) == .transient, "\(category.name)")
        }
        let exhausted = mapAuthRequestError(amplifyShape(.failedAttemptsLimitExceeded), path: path)
        #expect(SessionFailureClass(classifying: exhausted) == .transient)
    }

    // MARK: One mapping serves all six calls, through the seam

    struct Operation: Sendable, CustomTestStringConvertible {
        let name: String
        let run: @MainActor @Sendable (AuthService) async throws -> Void
        var testDescription: String { name }
    }

    static let operations: [Operation] = [
        Operation(name: "signUp") { service in
            _ = try await service.signUp(username: "a@b.co", password: "pw", email: "a@b.co")
        },
        Operation(name: "confirmSignUp") { try await $0.confirmSignUp(username: "a@b.co", code: "123456") },
        Operation(name: "resendCode") { try await $0.resendCode(username: "a@b.co") },
        Operation(name: "forgotPassword") { try await $0.forgotPassword(username: "a@b.co") },
        Operation(name: "confirmForgotPassword") {
            try await $0.confirmForgotPassword(username: "a@b.co", newPassword: "pw", code: "123456")
        },
    ]

    @Test("every account operation reaches the seam and maps by type", arguments: operations)
    @MainActor
    func accountOperationsMapThroughTheSeam(_ operation: Operation) async {
        let client = makeSignedOutClient()
        await client.failAccountOperations(with: amplifyShape(.codeMismatch))
        let service = makeService(client)
        await #expect {
            try await operation.run(service)
        } throws: { error in
            (error as? AppError)?.errorDescription == "The verification code is incorrect. Please try again."
        }
        #expect(await client.accountOperationCallCount == 1)
    }

    @Test("sign-in maps by type through the same seam")
    @MainActor
    func signInMapsThroughTheSeam() async {
        let client = makeSignedOutClient()
        await client.failSignIns(with: amplifyShape(.limitExceeded))
        await #expect {
            _ = try await makeService(client).signIn(username: "a@b.co", password: "pw")
        } throws: { error in
            (error as? AppError)?.code == "rate_limited"
        }
        #expect(await client.signInCallCount == 1)
    }

    @Test("a transport failure on an account operation is offline, and an opaque one is generic")
    @MainActor
    func nonAmplifyFailures() async {
        let client = makeSignedOutClient()
        await client.failAccountOperations(with: URLError(.notConnectedToInternet))
        let service = makeService(client)
        await #expect { try await service.resendCode(username: "a@b.co") } throws: { error in
            (error as? AppError)?.code == "offline"
        }
        struct Opaque: Error {}
        await client.failAccountOperations(with: Opaque())
        await #expect { try await service.resendCode(username: "a@b.co") } throws: { error in
            (error as? AppError)?.errorDescription == Self.generic
        }
    }

    // MARK: Both unconfirmed shapes are one failure

    @Test("Amplify's returned confirmSignUp step becomes the seam's outcome")
    func returnedStepIsTheOutcome() {
        #expect(CognitoSignInOutcome(AuthSignInResult(nextStep: .confirmSignUp(nil))) == .confirmSignUp)
        #expect(CognitoSignInOutcome(AuthSignInResult(nextStep: .resetPassword(nil))) == .resetPassword)
        #expect(CognitoSignInOutcome(AuthSignInResult(nextStep: .done)) == .signedIn)
        #expect(CognitoSignInOutcome(AuthSignInResult(nextStep: .confirmSignInWithTOTPCode)) == .additionalStepRequired)
    }

    @Test("a returned step and a thrown error are the same not-confirmed failure")
    @MainActor
    func bothUnconfirmedShapesAgree() async {
        let returning = makeSignedOutClient()
        await returning.answerSignIn(with: .confirmSignUp)
        let throwing = makeSignedOutClient()
        await throwing.failSignIns(with: amplifyShape(.userNotConfirmed))

        for client in [returning, throwing] {
            await #expect {
                _ = try await makeService(client).signIn(username: "a@b.co", password: "pw")
            } throws: { error in
                (error as? AppError)?.isUserNotConfirmed == true
                    && (error as? AppError)?.errorDescription == "Please verify your email before signing in."
            }
        }
    }
}

extension Error {
    fileprivate var appErrorMessage: String? { (self as? AppError)?.errorDescription }
}

private func makeSignedOutClient() -> ScriptedCognitoSessionClient {
    ScriptedCognitoSessionClient(
        session: .init(isSignedIn: false, tokens: nil),
        user: .init(userId: subjectA, username: "reader", email: nil)
    )
}

@MainActor
private func makeService(_ client: ScriptedCognitoSessionClient) -> AuthService {
    AuthService(config: makeAuthConfig(), tokenStore: InMemoryTokenStore(), sessionClient: client)
}
