import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// MARK: - Fixtures

/// `GET`/`POST /book/me/terms` 200 bodies in the deployed shape
/// (`app/app/api/book/_lib/terms-consent-core.ts` :211-229 and
/// `app/app/api/book/me/terms/route.test.ts` at backend `f6c776d`).
enum ScenarioTermsFixture {
    static func status(version: String = "2026-10-01", conduct: String) -> String {
        #"{"currentTermsVersion":"\#(version)","terms":{"acceptedAt":null,"version":null},"#
            + #""conduct":{"acceptedAt":null,"version":null},"requiresTermsAcceptance":true,"#
            + #""requiresConductAcceptance":\#(conduct)}"#
    }

    static let conductRequired = status(conduct: "true")
    static let conductAccepted = status(conduct: "false")
    /// The flag absent: unknown, never "not required".
    static let conductMissing = #"{"currentTermsVersion":"2026-10-01","requiresTermsAcceptance":false}"#
}

/// An `AIProcessingConsent` over a throwaway `UserDefaults` suite.
struct ScenarioConsentSuite {
    let name = "com.cf.tests.scenario-gate.\(UUID().uuidString)"
    var consent: AIProcessingConsent { AIProcessingConsent(suiteName: name) }
    func tearDown() { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
}

extension ScenarioRepository {
    /// The suite and namespace in which ``withSubmissionGatesOpen(apiClient:)``
    /// grants AI-processing consent.
    static let openGatesSuite = "com.cf.tests.scenario-gates-open"
    static let openGatesNamespace = "account-v1-scenario-gates-open"

    /// A repository whose submission gates are open, for tests about what a
    /// send does: AI-processing consent is granted for a test namespace, and the
    /// terms calls go to their own stub host answering "Conduct accepted", so
    /// the scenario host's request log holds only scenario requests. The gate
    /// itself is unchanged: this only answers it.
    static func withSubmissionGatesOpen(apiClient: APIClient) -> ScenarioRepository {
        let consent = AIProcessingConsent(suiteName: openGatesSuite)
        consent.grant(forAccount: openGatesNamespace)
        let (terms, _) = ApplyRouteStub.client([
            "GET /book/me/terms": [.json(200, ScenarioTermsFixture.conductAccepted)],
        ])
        return ScenarioRepository(
            apiClient: apiClient,
            modelContainer: nil,
            consentNamespace: openGatesNamespace,
            aiConsent: consent,
            termsClient: terms
        )
    }
}

// MARK: - Suite

/// Red-team target V (V2-15): a scenario submission sends nothing until this
/// account agreed to AI processing (OD-09, keyed by its `storageNamespace`) and
/// the server confirmed its Code of Conduct (OD-20). Each gate records Conduct
/// only and never a version of its own.
@Suite("V2-15 scenario submission gates")
@MainActor
struct ScenarioSubmissionGateTests {
    private static let submission = #"""
    {"submission":{"submissionId":"s-9","title":"Coffee page","scenario":"Maya pours coffee every morning and reads one page.",
     "whatToDo":"Read a page while the coffee brews.","whyItMatters":"It anchors a new habit to an old one.","scope":"personal",
     "status":"pending","createdAt":"2026-09-26T12:00:00.000Z"},"points":140}
    """#
    private static let listed = #"{"approvedScenarios":[],"mySubmissions":[],"points":140}"#
    private static let namespace = "account-v1-scenario-gate-test"

    private func model(_ repository: ScenarioRepository) -> ScenariosModel {
        let model = ScenariosModel(repository: repository, bookId: "b1", chapterNumber: 2)
        model.title = "Coffee page"
        model.scenario = "Maya pours coffee every morning and reads one page."
        model.whatToDo = "Read a page while the coffee brews."
        model.whyItMatters = "It anchors a new habit to an old one."
        model.selectedScope = .personal
        return model
    }

    private func client(
        terms: [StubAnswer],
        accept: [StubAnswer] = [.json(200, ScenarioTermsFixture.conductAccepted)]
    ) -> (APIClient, String) {
        let (client, host) = ApplyRouteStub.client([
            "GET /book/me/terms": terms,
            "POST /book/me/terms": accept,
            "POST /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.submission)],
            "GET /book/me/books/b1/chapters/2/scenarios": [.json(200, Self.listed)],
        ])
        return (client, host)
    }

    private func scenarioPosts(_ host: String) -> Int {
        ApplyRouteStub.requests(host: host).filter { $0.method == "POST" && $0.path.hasSuffix("/scenarios") }.count
    }

    private func termsPosts(_ host: String) -> [RecordedRequest] {
        ApplyRouteStub.requests(host: host).filter { $0.method == "POST" && $0.path.hasSuffix("/book/me/terms") }
    }

    /// The line above Submit names the same company as the sheet Submit may open.
    @Test("the line above Submit names who reviews the text")
    @MainActor
    func disclosureNamesTheProcessor() {
        #expect(ComposeScenarioView.moderationDisclosureText.contains("Anthropic"))
        #expect(ComposeScenarioView.moderationDisclosureText.contains("other readers of this book may see it"))
    }

    @Test("no scenario POST without AI consent")
    func noScenarioPostWithoutAIConsent() async throws {
        let suite = ScenarioConsentSuite(); defer { suite.tearDown() }
        let (client, host) = client(terms: [.json(200, ScenarioTermsFixture.conductAccepted)])
        let repo = ScenarioRepository(apiClient: client, consentNamespace: Self.namespace, aiConsent: suite.consent)
        let model = model(repo)

        await model.submitScenario()
        #expect(model.submissionGate == .needsAIConsent)
        #expect(model.submitState == .idle, "nothing may be claimed for a send that never went")
        #expect(ApplyRouteStub.requests(host: host).isEmpty, "a request went out before AI consent")
        #expect(model.title == "Coffee page")

        // Agree on the disclosure records this account's consent and sends once.
        await model.agreeToAIProcessing()
        #expect(suite.consent.isGranted(forAccount: Self.namespace))
        #expect(scenarioPosts(host) == 1)
        guard case .accepted = model.submitState else {
            Issue.record("expected the agreed submission to be accepted, got \(model.submitState)")
            return
        }
        // Another account's namespace never inherits the consent.
        #expect(!suite.consent.isGranted(forAccount: "account-v1-someone-else"))
    }

    enum ConductCase: String, CaseIterable, Sendable {
        case required, notFound, offline, missingFlag
    }

    @Test("no scenario POST without confirmed Conduct", arguments: ConductCase.allCases)
    func noScenarioPostWithoutConfirmedConduct(_ conduct: ConductCase) async throws {
        let suite = ScenarioConsentSuite(); defer { suite.tearDown() }
        suite.consent.grant(forAccount: Self.namespace)
        let answer: StubAnswer = switch conduct {
        case .required: .json(200, ScenarioTermsFixture.conductRequired)
        case .notFound: .error(404, "not_found")
        case .offline: .offline
        case .missingFlag: .json(200, ScenarioTermsFixture.conductMissing)
        }
        let (client, host) = client(terms: [answer, .json(200, ScenarioTermsFixture.conductRequired)])
        let model = model(ScenarioRepository(apiClient: client, consentNamespace: Self.namespace, aiConsent: suite.consent))

        await model.submitScenario()
        #expect(scenarioPosts(host) == 0, "\(conduct.rawValue): a scenario POST went out before Conduct was confirmed")
        #expect(termsPosts(host).isEmpty, "\(conduct.rawValue): Conduct was recorded without a tap")
        #expect(model.submitState == .idle)

        if conduct != .required {
            guard case .conductFailed = model.submissionGate else {
                Issue.record("\(conduct.rawValue): an unknown status must hold with Retry, got \(model.submissionGate)")
                return
            }
            await model.agreeToConduct()   // nothing to agree to: sends nothing
            #expect(termsPosts(host).isEmpty)
            await model.retrySubmissionGate()   // the second GET answers "required"
        }

        let shown = try #require(TermsAcceptanceBody(version: "2026-10-01", documents: [.conduct]))
        #expect(model.submissionGate == .needsConduct(shown), "\(conduct.rawValue): \(model.submissionGate)")
        #expect(scenarioPosts(host) == 0)

        // I Agree: one POST naming only Conduct at the version shown, then the send.
        await model.agreeToConduct()
        let posted = termsPosts(host)
        #expect(posted.count == 1)
        #expect(posted.first?.bodyObject?["documents"] as? [String] == ["conduct"])
        #expect(posted.first?.bodyObject?["version"] as? String == "2026-10-01")
        #expect(scenarioPosts(host) == 1)
        let order = ApplyRouteStub.requests(host: host).map { "\($0.method) \($0.path.hasSuffix("/terms") ? "terms" : "scenarios")" }
        #expect(order.firstIndex(of: "POST terms") ?? .max < order.firstIndex(of: "POST scenarios") ?? -1)
    }

    @Test("decline sends nothing")
    func declineSendsNothing() async throws {
        let suite = ScenarioConsentSuite(); defer { suite.tearDown() }
        let (client, host) = client(terms: [.json(200, ScenarioTermsFixture.conductRequired)])
        let model = model(ScenarioRepository(apiClient: client, consentNamespace: Self.namespace, aiConsent: suite.consent))

        // Not now on the AI-processing disclosure.
        await model.submitScenario()
        #expect(model.submissionGate == .needsAIConsent)
        model.declineAIProcessing()
        #expect(model.submissionGate == .idle)
        #expect(!suite.consent.isGranted(forAccount: Self.namespace), "Not now recorded consent")
        #expect(ApplyRouteStub.requests(host: host).isEmpty)
        await model.agreeToAIProcessing()   // the disclosure is gone: nothing to agree to
        #expect(!suite.consent.isGranted(forAccount: Self.namespace))
        #expect(ApplyRouteStub.requests(host: host).isEmpty)

        // Not now on the Code of Conduct step.
        suite.consent.grant(forAccount: Self.namespace)
        await model.submitScenario()
        guard case .needsConduct = model.submissionGate else {
            Issue.record("expected the Conduct step, got \(model.submissionGate)")
            return
        }
        model.declineConduct()
        #expect(model.submissionGate == .idle)
        #expect(termsPosts(host).isEmpty)
        #expect(scenarioPosts(host) == 0)
        #expect(model.title == "Coffee page", "the draft stays")
    }

    @Test("a nil namespace blocks")
    func nilNamespaceBlocks() async throws {
        let suite = ScenarioConsentSuite(); defer { suite.tearDown() }
        let (client, host) = client(terms: [.json(200, ScenarioTermsFixture.conductAccepted)])
        // The default: a repository built with no namespace.
        let model = model(ScenarioRepository(apiClient: client, aiConsent: suite.consent))

        await model.submitScenario()
        #expect(model.submissionGate == .accountUnavailable)
        await model.agreeToAIProcessing()
        #expect(model.submissionGate == .accountUnavailable)
        #expect(ApplyRouteStub.requests(host: host).isEmpty, "a request went out with no account namespace")

        // An empty namespace is the same unknown.
        let empty = self.model(ScenarioRepository(apiClient: client, consentNamespace: "", aiConsent: suite.consent))
        await empty.submitScenario()
        #expect(empty.submissionGate == .accountUnavailable)
        #expect(ApplyRouteStub.requests(host: host).isEmpty)

        // The repository fails closed on its own, whatever its caller checks:
        // without a namespace no consent reads as granted or can be recorded.
        for repo in [
            ScenarioRepository(apiClient: client, aiConsent: suite.consent),
            ScenarioRepository(apiClient: client, consentNamespace: "", aiConsent: suite.consent),
        ] {
            let label = repo.consentNamespace.map { "namespace \"\($0)\"" } ?? "no namespace"
            #expect(!repo.isAIProcessingConsentGranted, "\(label): consent read as granted")
            #expect(!repo.grantAIProcessingConsent(), "\(label): consent was recorded")
            #expect(!repo.isAIProcessingConsentGranted, "\(label): consent read as granted after a grant")
        }
    }

    @Test("an empty namespace never reads a stored shared key as granted")
    func emptyNamespaceIgnoresStoredSharedKey() throws {
        let suite = ScenarioConsentSuite(); defer { suite.tearDown() }
        let defaults = try #require(UserDefaults(suiteName: suite.name))
        let (client, _) = client(terms: [.json(200, ScenarioTermsFixture.conductAccepted)])
        // The key an empty namespace maps to, written directly at the current
        // disclosure version. No app path writes it (grant and withdraw both
        // refuse ""), so only the read-side refusal keeps it from granting.
        defaults.set(AIProcessingConsent.disclosureVersion, forKey: "account..aiProcessingConsent.disclosureVersion")
        // Control: the same key shape seeded for a real namespace reads as
        // granted, so the seed reaches the store the repository reads.
        defaults.set(
            AIProcessingConsent.disclosureVersion,
            forKey: "account.\(Self.namespace).aiProcessingConsent.disclosureVersion"
        )
        let control = ScenarioRepository(apiClient: client, consentNamespace: Self.namespace, aiConsent: suite.consent)
        #expect(control.isAIProcessingConsentGranted, "the seeded key did not reach the consent store")

        let empty = ScenarioRepository(apiClient: client, consentNamespace: "", aiConsent: suite.consent)
        #expect(!empty.isAIProcessingConsentGranted, "an empty namespace read the stored shared key as granted")
        #expect(!suite.consent.isGranted(forAccount: ""), "AIProcessingConsent granted an empty namespace")
    }

    @Test("a stale Conduct version re-reads the status and waits for a new tap")
    func staleConductVersionRefetchesAndWaits() async throws {
        let suite = ScenarioConsentSuite(); defer { suite.tearDown() }
        suite.consent.grant(forAccount: Self.namespace)
        let (client, host) = client(
            terms: [
                .json(200, ScenarioTermsFixture.status(version: "v1", conduct: "true")),
                .json(200, ScenarioTermsFixture.status(version: "v2", conduct: "true")),
            ],
            accept: [.error(409, TermsAcceptanceBody.versionMismatchCode), .json(200, ScenarioTermsFixture.conductAccepted)]
        )
        let model = model(ScenarioRepository(apiClient: client, consentNamespace: Self.namespace, aiConsent: suite.consent))
        await model.submitScenario()
        #expect(model.submissionGate == .needsConduct(try #require(TermsAcceptanceBody(version: "v1", documents: [.conduct]))))

        // The server moved to v2 while the step showed v1: the 409 re-reads the
        // status, shows v2, and sends nothing more without a new tap.
        await model.agreeToConduct()
        let v2 = try #require(TermsAcceptanceBody(version: "v2", documents: [.conduct]))
        #expect(model.submissionGate == .needsConduct(v2), "the step must show the current version: \(model.submissionGate)")
        #expect(termsPosts(host).count == 1)
        #expect(scenarioPosts(host) == 0, "a 409 never continues by itself")

        await model.agreeToConduct()
        #expect(termsPosts(host).compactMap { $0.bodyObject?["version"] as? String } == ["v1", "v2"])
        #expect(scenarioPosts(host) == 1)
    }

    enum StillRequiringCase: String, CaseIterable, Sendable {
        case conductStillRequired, flagMissing
    }

    @Test("a 200 to I Agree that does not confirm Conduct sends no scenario", arguments: StillRequiringCase.allCases)
    func unconfirmedAcceptanceSendsNoScenario(_ answer: StillRequiringCase) async throws {
        let suite = ScenarioConsentSuite(); defer { suite.tearDown() }
        suite.consent.grant(forAccount: Self.namespace)
        let accepted = switch answer {
        case .conductStillRequired: ScenarioTermsFixture.conductRequired
        case .flagMissing: ScenarioTermsFixture.conductMissing
        }
        let (client, host) = client(
            terms: [.json(200, ScenarioTermsFixture.conductRequired)],
            accept: [.json(200, accepted)]
        )
        let repo = ScenarioRepository(apiClient: client, consentNamespace: Self.namespace, aiConsent: suite.consent)
        let model = model(repo)
        await model.submitScenario()
        guard case .needsConduct = model.submissionGate else {
            Issue.record("\(answer.rawValue): expected the Conduct step, got \(model.submissionGate)")
            return
        }

        await model.agreeToConduct()
        guard case .conductFailed = model.submissionGate else {
            Issue.record("\(answer.rawValue): a 200 that proves nothing must hold with Retry, got \(model.submissionGate)")
            return
        }
        #expect(termsPosts(host).count == 1)
        #expect(scenarioPosts(host) == 0, "\(answer.rawValue): a scenario POST went out on an unconfirmed acceptance")

        // The repository did not record a confirmation either: the next check asks the server again.
        let getsBefore = ApplyRouteStub.requests(host: host).filter { $0.method == "GET" && $0.path.hasSuffix("/book/me/terms") }.count
        #expect(try await repo.conductDecision() != .confirmed)
        let getsAfter = ApplyRouteStub.requests(host: host).filter { $0.method == "GET" && $0.path.hasSuffix("/book/me/terms") }.count
        #expect(getsAfter == getsBefore + 1, "\(answer.rawValue): an unconfirmed acceptance was cached as confirmed")
    }
}
