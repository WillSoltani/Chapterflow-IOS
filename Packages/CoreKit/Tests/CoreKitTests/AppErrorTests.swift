import Testing
import Foundation
@testable import CoreKit

@Suite("AppError")
struct AppErrorTests {
    @Test("every case has a non-empty user-facing description")
    func allCasesHaveMessages() {
        let cases: [AppError] = [
            .unauthenticated,
            .reauthRequired,
            .verifierUnavailable,
            .rateLimited(retryAfter: nil),
            .rateLimited(retryAfter: 30),
            .forbidden,
            .offline,
            .invalidInput("Title is required."),
            .notFound,
            .server(code: "E_SERVER", message: "Boom", requestId: "req-1"),
            .decoding(DecodingError.valueNotFound(String.self, .init(codingPath: [], debugDescription: "x")))
        ]
        for error in cases {
            let description = error.errorDescription ?? ""
            #expect(!description.isEmpty)
        }
    }

    @Test("rate limited surfaces the retry-after seconds")
    func rateLimitedMessage() {
        let message = AppError.rateLimited(retryAfter: 30).errorDescription ?? ""
        #expect(message.contains("30"))
    }

    @Test("invalid input echoes its message verbatim")
    func invalidInputMessage() {
        let message = AppError.invalidInput("Email looks off.").errorDescription
        #expect(message == "Email looks off.")
    }

    @Test("server error prefers the server message, falls back when empty")
    func serverMessage() {
        #expect(AppError.server(code: "X", message: "Downstream failed", requestId: nil).errorDescription == "Downstream failed")
        let fallback = AppError.server(code: "X", message: "", requestId: nil).errorDescription ?? ""
        #expect(!fallback.isEmpty)
    }

    @Test("code is stable and non-empty for each case")
    func codes() {
        #expect(AppError.unauthenticated.code == "unauthenticated")
        #expect(AppError.rateLimited(retryAfter: nil).code == "rate_limited")
        #expect(AppError.server(code: "E_CUSTOM", message: "m", requestId: nil).code == "E_CUSTOM")
        #expect(AppError.server(code: "", message: "m", requestId: nil).code == "server")
        #expect(AppError.decoding(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: ""))).code == "decoding")
    }

    @Test("auth failures are flagged")
    func authFlags() {
        #expect(AppError.unauthenticated.isAuthenticationFailure)
        #expect(AppError.reauthRequired.isAuthenticationFailure)
        #expect(!AppError.offline.isAuthenticationFailure)
    }

    @Test("retryable classification")
    func retryable() {
        #expect(AppError.offline.isRetryable)
        #expect(AppError.rateLimited(retryAfter: 1).isRetryable)
        #expect(!AppError.notFound.isRetryable)
        #expect(!AppError.invalidInput("x").isRetryable)
    }

    // MARK: Additive payloads (W2-AI-ASK, TYPED4XX / DAILYCAP)

    @Test("constructions without the additive payloads keep their pre-W2 meaning")
    func additivePayloadDefaults() {
        let server = AppError.server(code: "E", message: "m", requestId: "r")
        #expect(server.clientRefusal == nil)
        #expect(server.isRetryable)
        #expect(server.serverEnvelope == AppError.ServerEnvelope(code: "E", message: "m", requestId: "r"))

        let burst = AppError.rateLimited(retryAfter: 5)
        #expect(!burst.isDailyLimit)
        #expect(burst.isRetryable)
        #expect(burst.serverEnvelope == nil)
        #expect((burst.errorDescription ?? "").contains("5 seconds"))

        #expect(AppError.invalidInput("x").serverEnvelope == nil)
        #expect(AppError.forbidden.forbiddenReason == nil)
        #expect(!AppError.forbidden.isUpgradeRequired)
    }

    @Test("a refused .server value is not retryable and keeps its code and message", arguments: [
        AppError.ClientRefusal.badRequest, .paymentRequired, .forbidden,
    ])
    func refusalsAreNotRetryable(_ refusal: AppError.ClientRefusal) {
        let error = AppError.server(code: "chapter_locked", message: "This chapter is locked.", requestId: nil, refusal: refusal)
        #expect(!error.isRetryable)
        #expect(error.code == "chapter_locked")
        #expect(error.errorDescription == "This chapter is locked.")
        #expect(error.clientRefusal == refusal)
        #expect(error.isUpgradeRequired == (refusal == .paymentRequired))
        #expect((error.forbiddenReason == .chapterLocked) == (refusal == .forbidden))
        let empty = AppError.server(code: "x", message: "", requestId: nil, refusal: refusal)
        #expect(!(empty.errorDescription ?? "").contains("try again"), "a refusal never invites a retry")
        #expect(!(empty.errorDescription ?? "").isEmpty)
    }

    @Test("a daily cap is not retryable and reads as the server's message")
    func dailyCap() {
        let envelope = AppError.ServerEnvelope(code: "question_limit", message: "Daily question limit reached (20/day)", requestId: "r")
        let error = AppError.rateLimited(retryAfter: nil, envelope: envelope, scope: .daily)
        #expect(error.isDailyLimit)
        #expect(!error.isRetryable)
        #expect(error.errorDescription == "Daily question limit reached (20/day)")
        #expect(error.serverEnvelope == envelope)
        #expect(error.code == "rate_limited")

        let noMessage = AppError.rateLimited(retryAfter: nil, scope: .daily)
        #expect(!(noMessage.errorDescription ?? "going a little fast").contains("going a little fast"))
        #expect(!(noMessage.errorDescription ?? "").isEmpty)
    }

    @Test("only a burst 429 is retryable; every scope keeps the case's own code")
    func rateLimitScopes() {
        let scopes: [AppError.RateLimitScope] = [.burst, .daily, .quizAttempts, .freeBookReview]
        for scope in scopes {
            let error = AppError.rateLimited(retryAfter: nil, scope: scope)
            #expect(error.rateLimitScope == scope)
            #expect(error.isRetryable == (scope == .burst), "\(scope)")
            #expect(error.isDailyLimit == (scope == .daily), "\(scope)")
            #expect(error.code == "rate_limited")
        }
        #expect(AppError.rateLimited(retryAfter: 5).rateLimitScope == .burst, "the default is unchanged")
        #expect(AppError.offline.rateLimitScope == nil)
    }

    // MARK: W4-SESSION-NETWORK (DEGRADED, THROTTLE)

    @Test("the local-auth failure is a typed, non-auth, non-server value that never says signed out")
    func localAuthUnavailable() {
        let error = AppError.localAuthUnavailable
        #expect(error.isLocalAuthUnavailable)
        #expect(error.code == "local_auth_unavailable")
        #expect(!error.isAuthenticationFailure, "nothing signs out on it")
        #expect(error.clientRefusal == nil)
        #expect(error.serverEnvelope == nil, "the server said nothing")
        let description = error.errorDescription ?? ""
        #expect(!description.isEmpty)
        #expect(!description.contains("signed out"))
        #expect(description != AppError.unauthenticated.errorDescription)
    }

    @Test("only the client-built value is the local-auth failure")
    func localAuthUnavailableIsNotForgeable() {
        #expect(!AppError.server(code: "local_auth_unavailable", message: "m", requestId: "req-1").isLocalAuthUnavailable)
        #expect(!AppError.server(code: "E", message: "m", requestId: nil).isLocalAuthUnavailable)
        #expect(!AppError.offline.isLocalAuthUnavailable)
    }

    @Test("a 503 throttled value is retryable, unrefused and says the service is busy")
    func serviceBusy() {
        let error = AppError.server(code: "throttled", message: "The service is temporarily busy. Please retry.", requestId: "req-503")
        #expect(error.isServiceBusy)
        #expect(error.isRetryable)
        #expect(!error.isAuthenticationFailure)
        #expect(!(error.errorDescription ?? "").contains("going a little fast"))
        #expect(!AppError.server(code: "throttled", message: "", requestId: nil, refusal: .badRequest).isServiceBusy)
        #expect(!AppError.rateLimited(retryAfter: 1).isServiceBusy)
    }
}
