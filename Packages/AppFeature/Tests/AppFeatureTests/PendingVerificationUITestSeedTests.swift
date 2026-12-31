import AuthKit
import Foundation
import Testing
@testable import AppFeature

/// The DEBUG seed behind Welcome's XCUI journey runs only in a hermetic launch
/// that has no bypassed session, as `isHermeticDeferredAuthUITest` does.
@Suite("Pending verification UI-test seed")
@MainActor
struct PendingVerificationUITestSeedTests {
    private let hermetic = [
        "CF_UITEST_PENDING_VERIFICATION": "reader@example.com",
        "CF_STUB_SERVER": "1",
        "CF_HERMETIC_TEST_CONFIGURATION": "1",
    ]

    private func seeded(_ environment: [String: String]) throws -> String? {
        let defaults = try #require(UserDefaults(suiteName: "test.appfeature.seed.\(UUID().uuidString)"))
        let store = UserDefaultsPendingVerificationStore(defaults: defaults)
        AppModel.seedPendingVerificationForUITest(environment: environment, store: store)
        return store.load()?.email
    }

    @Test("a hermetic signed-out launch seeds the email")
    func hermeticLaunchSeeds() throws {
        #expect(try seeded(hermetic) == "reader@example.com")
    }

    @Test(
        "anything less than a hermetic signed-out launch seeds nothing",
        arguments: ["CF_UITEST_PENDING_VERIFICATION", "CF_STUB_SERVER", "CF_HERMETIC_TEST_CONFIGURATION"]
    )
    func incompleteLaunchSeedsNothing(_ missing: String) throws {
        var environment = hermetic
        environment[missing] = nil
        #expect(try seeded(environment) == nil)
    }

    @Test("a bypassed session seeds nothing")
    func bypassSeedsNothing() throws {
        var environment = hermetic
        environment["CF_UITEST_BYPASS_AUTH"] = "1"
        #expect(try seeded(environment) == nil)
    }
}
