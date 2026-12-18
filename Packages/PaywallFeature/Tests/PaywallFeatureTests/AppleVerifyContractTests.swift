import Foundation
import Testing
import CoreKit
import Models
import Networking
@testable import PaywallFeature

/// CL-004 (VERIFY), red-team target A.
///
/// Every body here is the deployed builder's output
/// (`~/cf-wt/backend-ref` @ `ef6f6a7ee`, `app/app/api/book/_lib/apple-verify-service-core.ts:68-77`
/// and `:384-395`; see `DeployedAppleVerifyBodies`). The bytes go through
/// `MockAPIClient.setStub(.success(Data(...)))` and the real `apiClient.send` decode, never
/// through the `verificationOperation` seam, which skips decoding. At the wave base the
/// client decoded `EntitlementResponse` and every body threw
/// `AppError.decoding(keyNotFound "freeBookSlots")` with `finish()` never called.
@Suite("Apple verify reply contract (CL-004)")
struct AppleVerifyContractTests {

    @Test("the deployed active body (apple-verify-service-core.ts:384-395) and the expired body without proSource/currentPeriodEnd are accepted as the server verdict; finish runs once")
    func deployedBodiesAreTheVerdict() async throws {
        // Active body through the full transaction flight.
        let api = MockAPIClient()
        await stubVerify(api, body: DeployedAppleVerifyBodies.active)
        let service = makeVerdictService(api: api)
        let finishes = FinishCounter()

        let reply = try await service.processVerifiedTransaction(
            transactionID: 42,
            jwsRepresentation: "test-header.test-payload.test-signature",
            finish: { await finishes.bump() }
        )

        #expect(reply.transactionState == .active)
        #expect(reply.entitlement.plan == .pro)
        #expect(reply.entitlement.proStatus == "active")
        #expect(reply.entitlement.proSource == "apple")
        #expect(reply.entitlement.currentPeriodEnd == "2026-10-26T12:00:00.000Z")
        #expect(reply.entitlement.cancelAtPeriodEnd == false)
        #expect(reply.confirmsPro)
        #expect(await finishes.calls == 1)
        #expect(await service.entitlementChangeCountForTesting == 1)
        #expect(await verifyPostCount(api) == 1)

        // Expired fallback body (no proSource, no currentPeriodEnd) through verifyWithBackend.
        let expiredAPI = MockAPIClient()
        await stubVerify(expiredAPI, body: DeployedAppleVerifyBodies.expiredFallback)
        let expiredService = makeVerdictService(api: expiredAPI)
        let expired = try await expiredService.verifyWithBackend(
            jwsRepresentation: "test-header.test-payload.test-signature"
        )
        #expect(expired.transactionState == .expired)
        #expect(expired.entitlement.plan == .free)
        #expect(expired.entitlement.proStatus == "inactive")
        #expect(expired.entitlement.proSource == nil)
        #expect(expired.entitlement.currentPeriodEnd == nil)
        #expect(expired.confirmsPro == false)
        await service.stop()
        await expiredService.stop()
    }

    @Test("every deployed 2xx body finishes the transaction exactly once and signals one change", arguments: DeployedAppleVerifyBodies.all)
    func everyDeployedBodyFinishesOnce(body: String) async throws {
        let api = MockAPIClient()
        await stubVerify(api, body: body)
        let service = makeVerdictService(api: api)
        let finishes = FinishCounter()

        _ = try await service.processVerifiedTransaction(
            transactionID: 7,
            jwsRepresentation: "test-header.test-payload.test-signature",
            finish: { await finishes.bump() }
        )

        #expect(await finishes.calls == 1)
        #expect(await service.entitlementChangeCountForTesting == 1)
        #expect(await service.verificationFlightCountForTesting == 0)
        await service.stop()
    }

    @Test("a revoked transaction's body is a verdict that confirms no Pro")
    func revokedBodyConfirmsNoPro() async throws {
        let api = MockAPIClient()
        await stubVerify(api, body: DeployedAppleVerifyBodies.revokedFallback)
        let service = makeVerdictService(api: api)
        let reply = try await service.verifyWithBackend(jwsRepresentation: "test-header.test-payload.test-signature")
        #expect(reply.transactionState == .revoked)
        #expect(reply.entitlement.proStatus == "canceled")
        #expect(!reply.confirmsPro)
        await service.stop()
    }

    @Test("an Apple expiry on an account that keeps Stripe Pro still confirms the account's Pro (apple_only guard)")
    func appleExpiryKeepsStripePro() async throws {
        let api = MockAPIClient()
        await stubVerify(api, body: DeployedAppleVerifyBodies.expiredKeepsStripePro)
        let service = makeVerdictService(api: api)
        let reply = try await service.verifyWithBackend(jwsRepresentation: "test-header.test-payload.test-signature")
        #expect(reply.transactionState == .expired)
        #expect(reply.entitlement.proSource == "stripe")
        #expect(reply.confirmsPro)
        await service.stop()
    }

    @Test("a non-2xx verify never finishes and never signals a change")
    func non2xxNeverFinishes() async {
        let api = MockAPIClient()
        await stubVerify(api, failure: serverError("apple_verification_unavailable"))
        let service = makeVerdictService(api: api)
        let finishes = FinishCounter()

        await #expect(throws: AppError.self) {
            _ = try await service.processVerifiedTransaction(
                transactionID: 9,
                jwsRepresentation: "test-header.test-payload.test-signature",
                finish: { await finishes.bump() }
            )
        }
        #expect(await finishes.calls == 0)
        #expect(await service.entitlementChangeCountForTesting == 0)
        await service.stop()
    }

    @Test("the narrow reply decodes every deployed body while Entitlement decoding stays strict (missing counts are never 0)", arguments: DeployedAppleVerifyBodies.all)
    func entitlementDecodingIsNotLoosened(body: String) throws {
        let data = Data(body.utf8)
        _ = try JSONCoding.decoder.decode(AppleVerifyReply.self, from: data)
        #expect(throws: DecodingError.self) {
            _ = try JSONCoding.decoder.decode(EntitlementResponse.self, from: data)
        }
    }

    @Test("an unrecognised transaction state decodes as unknown, never active")
    func unknownTransactionState() throws {
        let body = #"{"transactionState":"suspended","entitlement":{"plan":"FREE","proStatus":"inactive","cancelAtPeriodEnd":false}}"#
        let reply = try JSONCoding.decoder.decode(AppleVerifyReply.self, from: Data(body.utf8))
        #expect(reply.transactionState == .unknown("suspended"))
        #expect(!reply.confirmsPro)
    }
}
