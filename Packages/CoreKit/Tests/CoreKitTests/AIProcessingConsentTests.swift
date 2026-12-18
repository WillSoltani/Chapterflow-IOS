import Foundation
import Testing
@testable import CoreKit

/// Red-team H, NL-app-store-submission-07 (Invariants 19-20): the AI-processing consent is
/// per account, default denied, survives a new store instance, and never leaks across accounts.
@Suite("AIProcessingConsent")
struct AIProcessingConsentTests {

    /// A private suite per test, removed afterwards.
    private static func withSuite(_ body: (String, UserDefaults) -> Void) {
        let name = "AIProcessingConsentTests-\(UUID().uuidString)"
        // swiftlint:disable:next force_unwrapping
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(name, defaults)
    }

    @Test("a new account reads denied")
    func defaultDenied() {
        Self.withSuite { name, _ in
            #expect(!AIProcessingConsent(suiteName: name).isGranted(forAccount: "ns-a"))
        }
    }

    @Test("granted for A survives a new store instance; B reads denied")
    func perAccountAndDurable() {
        Self.withSuite { name, _ in
            AIProcessingConsent(suiteName: name).grant(forAccount: "ns-a")

            // A relaunch: a new store over a new handle to the same suite.
            let relaunched = AIProcessingConsent(suiteName: name)
            #expect(relaunched.isGranted(forAccount: "ns-a"))
            #expect(!relaunched.isGranted(forAccount: "ns-b"), "account B must never inherit A's consent")
            #expect(!relaunched.isGranted(forAccount: "ns-a-suffix"))
            #expect(!relaunched.isGranted(forAccount: "ns"))
        }
    }

    @Test("withdraw returns the account to denied without touching another account")
    func withdraw() {
        Self.withSuite { name, _ in
            let consent = AIProcessingConsent(suiteName: name)
            consent.grant(forAccount: "ns-a")
            consent.grant(forAccount: "ns-b")
            consent.withdraw(forAccount: "ns-a")
            #expect(!consent.isGranted(forAccount: "ns-a"))
            #expect(consent.isGranted(forAccount: "ns-b"))
        }
    }

    @Test("an empty namespace is never granted and never written")
    func emptyNamespace() {
        Self.withSuite { name, defaults in
            let consent = AIProcessingConsent(suiteName: name)
            consent.grant(forAccount: "")
            #expect(!consent.isGranted(forAccount: ""))
            #expect(defaults.object(forKey: AIProcessingConsent.key(forAccount: "")) == nil)
        }
    }

    @Test("a decision recorded for an older disclosure version reads denied")
    func olderDisclosureVersionAsksAgain() {
        Self.withSuite { name, defaults in
            defaults.set(AIProcessingConsent.disclosureVersion - 1, forKey: AIProcessingConsent.key(forAccount: "ns-a"))
            #expect(!AIProcessingConsent(suiteName: name).isGranted(forAccount: "ns-a"))
        }
    }

    /// `Persistence`'s `AccountDefaultsPurge.accountKeys` (`Offline/AccountErasure.swift`) removes every
    /// key with the prefix `account.<namespace>.`; CoreKit cannot import Persistence, so the prefix is
    /// pinned here.
    @Test("the key sits under the prefix the account-erasure sweep removes, and stores no identifier")
    func keyIsSweptOnErasure() {
        Self.withSuite { name, defaults in
            let key = AIProcessingConsent.key(forAccount: "ns-a")
            #expect(key.hasPrefix("account.ns-a."))
            AIProcessingConsent(suiteName: name).grant(forAccount: "ns-a")
            #expect(defaults.object(forKey: key) as? Int == AIProcessingConsent.disclosureVersion)
        }
    }
}
