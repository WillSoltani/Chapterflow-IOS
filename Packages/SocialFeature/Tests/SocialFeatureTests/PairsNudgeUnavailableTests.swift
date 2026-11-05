import Foundation
import Testing
import CoreKit
import Networking
@testable import SocialFeature

// Carried wave-4 follow-up (W4-BE-FOLLOWUPS §8): a reading-partner nudge whose
// notification fails answers 503 `nudge_unavailable`
// (`~/cf-wt/backend-integration` `app/app/api/book/me/pairs/[partnerId]/nudge/route.ts:88-93`,
// "The nudge could not be delivered. Please try again.") instead of a false
// `{sent: true}`, and releases the sender's slot for the day. This pins what
// the app already does at the wave-5 base: the failure is shown, the nudge is
// not called sent, and Send a Nudge is still offered. Lives in its own file
// because `PairsTests.swift` is at 597 of swiftlint's 600 lines.

@MainActor
@Suite("Pair nudge 503 nudge_unavailable is a retryable failure")
struct PairsNudgeUnavailableTests {

    static let nudgePath = "/book/me/pairs/u-partner/nudge"
    static let unavailable = SocialHTTPAnswer(
        503,
        #"{"error":{"code":"nudge_unavailable","message":"The nudge could not be delivered. Please try again.","requestId":"req-0123456789abcdefghij"}}"#
    )

    @Test("a live 503 nudge_unavailable shows an error, is not called sent, and still offers the nudge")
    func nudgeUnavailableIsARetryableFailure() async throws {
        let (repository, host) = try SocialHTTPStub.liveRepository(["POST \(Self.nudgePath)": Self.unavailable])
        let model = PairsModel(repository: repository)

        await model.nudge(partnerId: "u-partner")

        #expect(SocialHTTPStub.requests(host: host).map { "\($0.method) \($0.path)" } == ["POST \(Self.nudgePath)"])
        #expect(model.operationError != nil, "the failed nudge showed nothing")
        #expect(model.operationError != PairsModel.nudgeLimitMessage, "a delivery failure is not the daily cap")
        #expect(model.lastNudgedPartnerId == nil, "the failed nudge was called sent")
        #expect(model.offersNudge(partnerId: "u-partner"), "the nudge is no longer offered for a retry")
    }
}
