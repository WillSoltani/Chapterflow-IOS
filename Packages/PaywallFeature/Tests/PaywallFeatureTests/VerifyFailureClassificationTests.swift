import Foundation
import Testing
import CoreKit
@testable import PaywallFeature

/// CL-051 (REJECTED), red-team target H: verify failures classified over `AppError`
/// exactly as `Networking/ErrorEnvelope.swift` maps the deployed envelope at the wave
/// base. Codes: `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/_lib/apple-verify-service-core.ts` (policy `:79-132`, binding
/// `:134-163`, JWS `:165-199`, `unsupported_transaction` `:275-287`/`:339-345`,
/// `transaction_already_claimed` `:293-298`/`:318-323`,
/// `entitlement_confirmation_unavailable` `:370-375`).
/// Re-run after W2-AI-ASK's error-mapping merge (integration note).
@Suite("Verify failure classification (CL-051)")
struct VerifyFailureClassificationTests {

    struct Case: Sendable, CustomTestStringConvertible {
        let error: AppError
        let expected: VerifyFailureClass
        let testDescription: String
    }

    /// Every 400/409 policy, binding and claim code the deployed route emits.
    static let permanentCodes: [(String, PermanentRejectionReason)] = [
        ("bundle_mismatch", .purchaseNotSupported),
        ("app_apple_id_mismatch", .purchaseNotSupported),
        ("transaction_environment_mismatch", .purchaseNotSupported),
        ("product_not_allowed", .purchaseNotSupported),
        ("subscription_group_mismatch", .purchaseNotSupported),
        ("unsupported_transaction_type", .purchaseNotSupported),
        ("unsupported_ownership_type", .purchaseNotSupported),
        ("family_shared_not_supported", .familySharingUnsupported),
        ("account_identifier_unsupported", .accountLinkUnavailable),
        ("account_token_required", .accountLinkUnavailable),
        ("account_token_malformed", .accountLinkUnavailable),
        ("account_token_mismatch", .linkedToAnotherAccount),
        ("unsupported_transaction", .purchaseNotSupported),
        ("transaction_already_claimed", .linkedToAnotherAccount),
    ]

    static let cases: [Case] = permanentCodes.map { code, reason in
        Case(error: serverError(code), expected: .permanent(reason), testDescription: "server \(code) → permanent")
    } + [
        // `400 invalid_transaction` (and any `400 invalid_*`) arrives as `.invalidInput`.
        Case(error: .invalidInput("The transaction is invalid."), expected: .permanent(.invalidTransaction), testDescription: "invalidInput → permanent"),
        Case(error: .offline, expected: .transient, testDescription: "offline → transient"),
        Case(error: .rateLimited(retryAfter: nil), expected: .transient, testDescription: "rateLimited(nil) → transient"),
        Case(error: .rateLimited(retryAfter: 30), expected: .transient, testDescription: "rateLimited(30) → transient"),
        Case(error: .verifierUnavailable, expected: .transient, testDescription: "verifierUnavailable → transient"),
        Case(error: .notFound, expected: .transient, testDescription: "notFound → transient"),
        Case(
            error: .decoding(DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "test"))),
            expected: .transient,
            testDescription: "decoding → transient"
        ),
        Case(error: serverError("apple_verification_unavailable"), expected: .transient, testDescription: "503 apple_verification_unavailable → transient"),
        Case(error: serverError("entitlement_confirmation_unavailable"), expected: .transient, testDescription: "503 entitlement_confirmation_unavailable → transient"),
        Case(error: serverError("a_code_this_client_has_never_seen"), expected: .transient, testDescription: "unknown server code → transient"),
        Case(error: serverError(""), expected: .transient, testDescription: "empty server code → transient"),
        Case(error: .unauthenticated, expected: .neither, testDescription: "unauthenticated → neither"),
        Case(error: .reauthRequired, expected: .neither, testDescription: "reauthRequired → neither"),
        Case(error: .forbidden, expected: .neither, testDescription: "forbidden → neither"),
    ]

    @Test("each AppError the verify route can produce has the deployed classification", arguments: cases)
    func classification(_ testCase: Case) {
        #expect(VerifyFailureClassifier.classify(testCase.error) == testCase.expected)
        // The `any Error` entry point used by the verify path agrees.
        let erased: any Error = testCase.error
        #expect(VerifyFailureClassifier.classify(erased) == testCase.expected)
    }

    @Test("the permanent code table is exactly the deployed 400/409 policy, binding and claim set")
    func permanentTableIsExhaustive() {
        let expected = Dictionary(uniqueKeysWithValues: Self.permanentCodes)
        #expect(VerifyFailureClassifier.permanentServerCodes == expected)
        #expect(VerifyFailureClassifier.permanentServerCodes.count == 14)
    }

    @Test("cancellation and the service's own lifecycle errors are never a verdict on the transaction")
    func lifecycleErrorsAreNeither() {
        #expect(VerifyFailureClassifier.classify(CancellationError()) == .neither)
        #expect(VerifyFailureClassifier.classify(StoreKitServiceError.inactive) == .neither)
        #expect(VerifyFailureClassifier.classify(StoreKitServiceError.accountBindingUnavailable) == .neither)
    }
}
