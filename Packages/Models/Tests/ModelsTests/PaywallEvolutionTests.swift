import Foundation
import Testing
@testable import Models

/// The paywall object is decoration on the entitlement reply: whatever is wrong
/// with it, the plan next to it must still be read.
@Suite("Paywall server evolution")
struct PaywallEvolutionTests {
    private static let entitlement = #"""
    {"plan":"FREE","freeBookSlots":2,"unlockedBookIds":[],"unlockedBooksCount":0,"remainingFreeStarts":2}
    """#

    private func reply(paywall: String) throws -> EntitlementResponse {
        let body = #"{"entitlement":\#(Self.entitlement),"paywall":\#(paywall)}"#
        return try JSONDecoder.chapterFlow.decode(EntitlementResponse.self, from: Data(body.utf8))
    }

    @Test("a missing, null or mistyped field costs only itself", arguments: [
        #"{"price":"$7.99","pricingTiers":[]}"#,
        #"{"price":"$7.99","pricingTiers":[],"benefits":null}"#,
        #"{"price":"$7.99","pricingTiers":[],"benefits":"Read every book"}"#,
        #"{"price":"$7.99","pricingTiers":[],"benefits":[]}"#
    ])
    func benefitsMayBeMissing(paywall: String) throws {
        let response = try reply(paywall: paywall)
        #expect(response.entitlement.plan == .free)
        #expect(response.paywall?.price == "$7.99")
        #expect(response.paywall?.benefits.isEmpty == true)
    }

    @Test("price and pricing tiers may be missing, null or mistyped", arguments: [
        #"{"benefits":["Read every book"]}"#,
        #"{"price":null,"pricingTiers":null,"benefits":["Read every book"]}"#,
        #"{"price":7.99,"pricingTiers":{},"benefits":["Read every book"]}"#
    ])
    func priceAndTiersMayBeMissing(paywall: String) throws {
        let decoded = try #require(try reply(paywall: paywall).paywall)
        #expect(decoded.price == nil)
        #expect(decoded.pricingTiers.isEmpty)
        #expect(decoded.benefits == ["Read every book"])
    }

    @Test("a malformed benefit or tier is dropped; the rest survive")
    func listsAreLossy() throws {
        let decoded = try #require(try reply(paywall: #"""
        {"price":"$7.99","benefits":["Read every book",null,3,{"text":"x"},"  ","Listen to narrated chapters"],
         "pricingTiers":[null,{"id":"pro_monthly","price":"$7.99"},{"id":4},"annual"]}
        """#).paywall)
        #expect(decoded.benefits == ["Read every book", "Listen to narrated chapters"])
        #expect(decoded.pricingTiers.map(\.id) == ["pro_monthly"])
    }

    @Test("a paywall that is absent, null or no object leaves the entitlement readable", arguments: ["null", "[]", #""soon""#])
    func paywallMayBeUnreadable(paywall: String) throws {
        let response = try reply(paywall: paywall)
        #expect(response.entitlement.plan == .free)
        #expect(response.paywall == nil)
    }

    @Test("a decoded paywall encodes and decodes to the same values")
    func roundTrips() throws {
        let first = try #require(try reply(paywall: #"{"benefits":["Read every book"]}"#).paywall)
        let again = try JSONDecoder.chapterFlow.decode(Paywall.self, from: JSONEncoder().encode(first))
        #expect(again.price == nil)
        #expect(again.pricingTiers.isEmpty)
        #expect(again.benefits == first.benefits)
    }
}
