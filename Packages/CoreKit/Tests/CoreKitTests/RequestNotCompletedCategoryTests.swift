import Foundation
import Testing
@testable import CoreKit

// V2-12 (W2-AI-ASK owner question 4, OWNER_DECISIONS §I): a 400 refusal that is
// not a validation error has a reviewed "Request not completed" category with
// no retry, instead of "Temporarily Unavailable" with a retry it cannot win.
@Suite("Request not completed")
struct RequestNotCompletedCategoryTests {
    @Test("a 400 .badRequest refusal maps to Request Not Completed with no retry")
    func badRequestRefusal() throws {
        for code in ["already_owned", "insufficient_points", "tier_required"] {
            let error = AppError.server(code: code, message: "server words", requestId: "req-0123456789abcdefghij", refusal: .badRequest)
            let mapped = try #require(UserFacingError.mapping(error))
            #expect(mapped.category == .requestNotCompleted)
            #expect(mapped.recovery == .none)
            #expect(mapped.title == "Request Not Completed")
            #expect(mapped.message == "ChapterFlow couldn't complete this request.")
            #expect(!mapped.message.contains("server words"), "fixed copy only, never backend text")
            #expect(mapped.supportCode == .requestNotCompleted)
            #expect(mapped.supportCode.rawValue == "CF-BD-REQUEST-001")
            #expect(mapped.requestId == "req-0123456789abcdefghij")
        }
    }

    @Test("an unrefused .server keeps Temporarily Unavailable with a retry")
    func unrefusedServerUnchanged() throws {
        let mapped = try #require(UserFacingError.mapping(AppError.server(code: "E", message: "m", requestId: nil)))
        #expect(mapped.category == .serviceUnavailable)
        #expect(mapped.recovery == .retry)
    }

    @Test("a 402 and a typed 403 keep their own categories")
    func otherRefusalsUnchanged() throws {
        let payment = try #require(UserFacingError.mapping(AppError.server(code: "paywall_book_limit", message: "", requestId: nil, refusal: .paymentRequired)))
        #expect(payment.category == .upgradeRequired)
        let locked = try #require(UserFacingError.mapping(AppError.server(code: "chapter_locked", message: "", requestId: nil, refusal: .forbidden)))
        #expect(locked.category == .lockedContent)
    }

    @Test("the local-auth failure renders as temporarily unavailable, never as signed out")
    func localAuthUnavailableIsNotSignedOut() throws {
        let mapped = try #require(UserFacingError.mapping(AppError.localAuthUnavailable))
        #expect(mapped.category == .serviceUnavailable)
        #expect(mapped.category != .authentication)
        #expect(mapped.recovery == .retry)
        #expect(!mapped.title.contains("Sign"))
    }
}
