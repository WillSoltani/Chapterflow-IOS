import Foundation
import Testing
@testable import AppFeature
import SettingsFeature

/// CR2-unaudited-surfaces-and-residual-contract-09 / OD-15 invariant 6, red-team E:
/// the one post-onboarding analytics prompt.
@Suite("Analytics consent prompt — when it may appear")
struct AnalyticsConsentPromptGateTests {

    @Test("the prompt shows once after onboarding, and never on an already-onboarded launch")
    func consentPromptShowsOnceAfterOnboardingAndNeverOnAnAlreadyOnboardedLaunch() {
        // Onboarding completes in this session: eligible exactly once.
        var session = AnalyticsConsentPromptGate()
        #expect(session.observe(.account(namespace: "ns-a", onboardingCompleted: false)) == nil)
        #expect(session.observe(.account(namespace: "ns-a", onboardingCompleted: true)) == "ns-a")
        #expect(
            session.observe(.account(namespace: "ns-a", onboardingCompleted: true)) == nil,
            "the prompt would show twice in one session"
        )
        // The view re-observing after a round trip through incomplete is still once.
        #expect(session.observe(.account(namespace: "ns-a", onboardingCompleted: false)) == nil)
        #expect(session.observe(.account(namespace: "ns-a", onboardingCompleted: true)) == nil)

        // A launch where onboarding was already complete never qualifies.
        var onboardedLaunch = AnalyticsConsentPromptGate()
        #expect(onboardedLaunch.observe(.account(namespace: "ns-b", onboardingCompleted: true)) == nil)
        #expect(onboardedLaunch.observe(.account(namespace: "ns-b", onboardingCompleted: true)) == nil)
    }

    @Test("a guest, or no active account, is never observed as eligible")
    func guestsNeverSeeThePrompt() {
        var gate = AnalyticsConsentPromptGate()
        #expect(gate.observe(.noAccount) == nil)
        #expect(gate.observe(.noAccount) == nil)
        // Onboarding seen for one account never makes another account eligible.
        #expect(gate.observe(.account(namespace: "ns-a", onboardingCompleted: false)) == nil)
        #expect(gate.observe(.account(namespace: "ns-c", onboardingCompleted: true)) == nil)
    }

    @Test("an eligible account is asked only when no decision is known")
    func onlyAnUndecidedAccountIsAsked() {
        #expect(AnalyticsConsentPromptGate.shouldPresent(localDecisionRecorded: false, server: .absent))
        #expect(!AnalyticsConsentPromptGate.shouldPresent(localDecisionRecorded: true, server: .absent))
        #expect(!AnalyticsConsentPromptGate.shouldPresent(localDecisionRecorded: false, server: .recorded(false)))
        #expect(!AnalyticsConsentPromptGate.shouldPresent(localDecisionRecorded: false, server: .recorded(true)))
        #expect(
            !AnalyticsConsentPromptGate.shouldPresent(localDecisionRecorded: false, server: nil),
            "a failed read is unknown, never 'no decision'"
        )
        #expect(!AnalyticsConsentPromptGate.shouldPresent(localDecisionRecorded: false, server: .unreadable))
    }

    /// The prompt is mounted on the ready root through the one `.ready` line of
    /// `ConfiguredAppRootView.swift` (changed in place; `AppRootView.swift` is not
    /// this package's). Without it the gate above decides for a view nobody shows.
    @Test("the ready root mounts the consent prompt")
    func readyRootMountsTheConsentPrompt() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AppFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // AppFeature (package root)
            .appending(path: "Sources/AppFeature/ConfiguredAppRootView.swift")
        let lines = try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        let readyCase = try #require(lines.firstIndex { $0.hasPrefix("case .ready(") })
        let mount = lines[readyCase + 1]
        #expect(mount.hasPrefix("AppRootView(model: model)"))
        #expect(mount.contains(".analyticsConsent" + "Prompt(model)"))
    }
}
