import Testing
import Foundation
@testable import RichNotificationCore

/// Delivery honesty: exactly once, never dropped, and never claiming media the
/// fetch did not produce.
@Suite("RichMedia — delivery gate")
struct RichMediaDeliveryGateTests {

    // MARK: - Populated

    @Test("a successful fetch delivers the enriched notification once")
    func successDeliversOnce() {
        var gate = RichMediaDeliveryGate()
        #expect(gate.resolve(mediaAvailable: true, refusal: nil) == .deliverWithMedia)
        #expect(gate.hasDelivered)
    }

    // MARK: - Refusal degrades visibly, never invisibly

    @Test("every refusal still delivers, and delivers plain", arguments: RichMediaRefusal.allCases)
    func everyRefusalDeliversPlain(refusal: RichMediaRefusal) {
        var gate = RichMediaDeliveryGate()
        let decision = gate.resolve(mediaAvailable: false, refusal: refusal)

        #expect(decision == .deliverPlain(refusal))
        #expect(decision.delivers, "a refused fetch must never drop the notification")
        #expect(decision.attachesMedia == false,
                "a refused fetch must never claim an image the user cannot see")
    }

    @Test("a payload with no media at all delivers plain with no reason")
    func noMediaDeliversPlain() {
        var gate = RichMediaDeliveryGate()
        let decision = gate.resolve(mediaAvailable: false, refusal: nil)
        #expect(decision == .deliverPlain(nil))
        #expect(decision.delivers)
    }

    // MARK: - Exactly once, under either race order

    @Test("time expiry after a delivered fetch does not deliver again")
    func expiryAfterFetchDoesNotRedeliver() {
        var gate = RichMediaDeliveryGate()
        #expect(gate.resolve(mediaAvailable: true, refusal: nil) == .deliverWithMedia)
        #expect(gate.resolveTimeExpiry() == .alreadyDelivered)
    }

    @Test("a fetch completing after time expiry does not deliver again")
    func fetchAfterExpiryDoesNotRedeliver() {
        var gate = RichMediaDeliveryGate()
        #expect(gate.resolveTimeExpiry() == .deliverPlain(.cancelled))
        #expect(gate.resolve(mediaAvailable: true, refusal: nil) == .alreadyDelivered,
                "media arriving after expiry must not deliver a second notification")
    }

    @Test("repeated resolution never delivers more than once")
    func repeatedResolutionDeliversOnce() {
        var gate = RichMediaDeliveryGate()
        var deliveries = 0
        for _ in 0..<10 where gate.resolve(mediaAvailable: false, refusal: .transportFailure).delivers {
            deliveries += 1
        }
        #expect(deliveries == 1)
    }

    // MARK: - Time expiry

    @Test("time expiry delivers the plain notification rather than nothing")
    func expiryDeliversPlain() {
        var gate = RichMediaDeliveryGate()
        let decision = gate.resolveTimeExpiry()
        #expect(decision.delivers, "a killed or expired extension must still deliver the alert")
        #expect(decision.attachesMedia == false)
        #expect(decision == .deliverPlain(.cancelled))
    }

    @Test("a fresh gate has delivered nothing")
    func freshGateHasNotDelivered() {
        #expect(RichMediaDeliveryGate().hasDelivered == false)
    }
}
