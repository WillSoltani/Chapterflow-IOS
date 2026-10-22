import Foundation
import Testing
@testable import CoreKit

/// CL-067: ``AnalyticsWireMapping`` is total over the collection surface,
/// claims nothing the surface does not hold, and the committed privacy
/// inventory names the envelope keys every beacon carries.
@Suite("Analytics wire mapping (CL-067)")
struct AnalyticsWireMappingTests {

    @Test("the mapping covers exactly the optional-analytics surface")
    func mappingIsTotalOverTheSurface() {
        let surface = AnalyticsCollectionSurface.optionalAnalytics
        let names = surface.map(\.name)
        #expect(Set(names).count == names.count, "two surface signals share a name")
        #expect(Set(AnalyticsWireMapping.signalsByName.keys) == Set(names))
        for signal in surface {
            #expect(signal.beaconType != nil, "\(signal.name) has no beacon type")
            let record = AnalyticsSignalRecord(
                name: signal.name,
                properties: Dictionary(uniqueKeysWithValues: signal.fields.map { ($0, "v") }),
                timestamp: Date(timeIntervalSince1970: 0)
            )
            guard case .success(let body) = AnalyticsWireMapping.body(for: record) else {
                Issue.record("\(signal.name) does not map")
                continue
            }
            #expect(DeployedAnalyticsRoutes.beaconViolations(body).isEmpty, "\(signal.name)")
        }
        #expect(DefaultAnalyticsClient.Path.beacon == DeployedAnalyticsRoutes.beaconPath)
        // Required diagnostics never go through the analytics facade.
        #expect(AnalyticsCollectionSurface.requiredDiagnostics.allSatisfy { $0.beaconType == nil })
    }

    @Test("no declared field collides with the envelope, and every body fits the route's key limit")
    func declaredFieldsFitTheBeacon() {
        let envelope = Set(AnalyticsWireMapping.envelopeFields)
        for signal in AnalyticsCollectionSurface.optionalAnalytics {
            #expect(envelope.isDisjoint(with: signal.fields), "\(signal.name) declares an envelope key")
            // `type` is not counted (`beacon/route.ts:109`); `event` and `occurredAt` are.
            #expect(signal.fields.count + 2 <= DeployedAnalyticsRoutes.beaconMaxPayloadKeys)
        }
        #expect(AnalyticsEvent.notificationSent(type: "t").properties.keys.sorted() == ["notificationType"])
        #expect(AnalyticsEvent.notificationOpened(type: "t", action: "a").properties.keys.sorted()
                == ["action", "notificationType"])
    }

    @Test("a record with an undeclared field or an unknown name does not map")
    func unmappableRecordsAreRefused() {
        let date = Date(timeIntervalSince1970: 0)
        let legacy = AnalyticsSignalRecord(name: "notification_sent", properties: ["type": "x"], timestamp: date)
        #expect(AnalyticsWireMapping.body(for: legacy) == .failure(.undeclaredField))
        let unknown = AnalyticsSignalRecord(name: "app_will_terminate", properties: [:], timestamp: date)
        #expect(AnalyticsWireMapping.body(for: unknown) == .failure(.unknownSignal))
    }

    @Test("an unregistered name is counted at the call and never queued or sent")
    func unregisteredNameIsCountedNotQueued() async {
        let spy = SpyTransport()
        let client = DefaultAnalyticsClient(transport: spy, consent: .granted, batchSize: 1)
        await client.record(.custom(name: "not_a_registered_signal", properties: [:]))
        await client.flush()
        #expect(await spy.isEmpty)
        #expect(await client.bufferedCount == 0)
        #expect(await client.deliveryStats.unmappable == 1)
    }

    @Test("only an explicit accepted:false is a decline")
    func declineIsReadFromTheBeaconBody() {
        let declined = Data(#"{"accepted":false,"reason":"analytics_disabled"}"#.utf8)
        #expect(AnalyticsWireMapping.isDeclined(responseBody: declined))
        #expect(AnalyticsWireMapping.isDeclined(
            responseBody: Data(#"{"accepted":false,"reason":"analytics_not_configured"}"#.utf8)
        ))
        #expect(!AnalyticsWireMapping.isDeclined(responseBody: Data(#"{"accepted":true}"#.utf8)))
        // track/route.ts:79 `{"recorded": false}` is a delivered request, not a decline.
        #expect(!AnalyticsWireMapping.isDeclined(responseBody: Data(#"{"recorded":false}"#.utf8)))
        #expect(!AnalyticsWireMapping.isDeclined(responseBody: Data()))
    }

    @Test("the privacy inventory names exactly the beacon envelope keys")
    func inventoryNamesTheBeaconEnvelope() throws {
        let root = try #require(PrivacyInventoryReconciliationTests.repoRoot(), "repo root not found")
        let data = try Data(contentsOf: root.appendingPathComponent("docs/privacy-inventory.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let envelope = try #require(object["beaconEnvelopeFields"] as? [String])
        #expect(envelope.sorted() == AnalyticsWireMapping.envelopeFields.sorted())
    }
}
