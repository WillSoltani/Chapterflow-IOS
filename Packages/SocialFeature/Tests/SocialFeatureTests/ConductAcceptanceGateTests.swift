import Testing
import Foundation
import CoreKit
import Networking
@testable import SocialFeature

// MARK: - Conduct doubles

/// Statuses in the deployed route's shape (`app/app/api/book/_lib/terms-consent-core.ts`
/// :211-229 at backend `f6c776d`), as `TermsAcceptanceStatus` values.
enum ConductStatusFixture {
    static func status(version: String? = "shown-version", conduct: Bool?) -> TermsAcceptanceStatus {
        TermsAcceptanceStatus(currentTermsVersion: version, requiresTermsAcceptance: true, requiresConductAcceptance: conduct)
    }

    /// Conduct accepted. Terms are still required: pairing must not care.
    static let accepted = status(conduct: false)
    static let required = status(conduct: true)
}

extension PairingConductTerms {
    /// A Conduct source reporting Conduct already accepted, for gate tests that
    /// are not about the Code of Conduct.
    static let alreadyAccepted = PairingConductTerms(
        fetchStatus: { ConductStatusFixture.accepted },
        accept: { _ in ConductStatusFixture.accepted }
    )
}

/// Answers the terms GET and POST from queues and logs every call, in order,
/// beside the pairing requests a test records.
actor ConductTermsRecorder {
    enum Answer: Sendable {
        case status(TermsAcceptanceStatus)
        case failure(AppError)
    }

    private var statusAnswers: [Answer]
    private var acceptAnswers: [Answer]
    private(set) var log: [String] = []
    private(set) var accepted: [TermsAcceptanceBody] = []

    init(status: [Answer], accept: [Answer] = [.status(ConductStatusFixture.accepted)]) {
        statusAnswers = status
        acceptAnswers = accept
    }

    func note(_ event: String) { log.append(event) }

    func fetch() throws -> TermsAcceptanceStatus {
        log.append("GET terms")
        return try Self.next(&statusAnswers)
    }

    func accept(_ request: TermsAcceptanceBody) throws -> TermsAcceptanceStatus {
        log.append("POST terms \(request.documents.map(\.rawValue)) \(request.version)")
        accepted.append(request)
        return try Self.next(&acceptAnswers)
    }

    /// The first answer, consumed while more remain; the last one repeats.
    private static func next(_ queue: inout [Answer]) throws -> TermsAcceptanceStatus {
        let answer = queue.count > 1 ? queue.removeFirst() : queue[0]
        switch answer {
        case .status(let status): return status
        case .failure(let error): throw error
        }
    }

    nonisolated var terms: PairingConductTerms {
        PairingConductTerms(fetchStatus: { try await self.fetch() }, accept: { try await self.accept($0) })
    }
}

// MARK: - Conduct before pairing (OD-20 existing readers)

/// Red-team target U: an existing reader accepts the Code of Conduct before the
/// first pairing invite is created or accepted. The consent sheet reads
/// `GET /book/me/terms`; when Conduct is required, I Agree sends exactly one
/// `POST` naming only Conduct at the GET's version, and the pairing request
/// runs only after a confirmed answer. Unknown is never "not required".
@Suite("OD-20 Conduct acceptance before pairing")
@MainActor
struct ConductAcceptanceGateTests {
    private typealias Fixture = ConductStatusFixture

    private func conductBody(_ version: String) throws -> TermsAcceptanceBody {
        try #require(TermsAcceptanceBody(version: version, documents: [.conduct]))
    }

    /// The pairing request a screen hands the gate: it only logs that it ran.
    private func pairing(_ recorder: ConductTermsRecorder) -> @MainActor (PairingConsent) async -> Void {
        { _ in await recorder.note("pairing") }
    }

    @Test("a required Conduct is recorded before any pairing request")
    func requiredConductIsRecordedBeforePairing() async throws {
        let recorder = ConductTermsRecorder(status: [.status(Fixture.required)])
        let gate = PairingConsentGate()

        await gate.perform(conduct: recorder.terms, pairing(recorder))
        #expect(gate.isAsking)
        #expect(gate.conduct == .required(try conductBody("shown-version")))
        #expect(await recorder.accepted.isEmpty, "nothing is accepted before I Agree")

        // I Agree: exactly one POST, Conduct only, at the version shown. A
        // second tap while it is in flight sends nothing.
        let posting = try #require(gate.agree(), "I Agree must send the Conduct acceptance")
        #expect(gate.agree() == nil, "a tap while the acceptance is in flight sent something")
        #expect(gate.conduct == .recording(try conductBody("shown-version")))
        await posting.value

        #expect(await recorder.accepted == [try conductBody("shown-version")])
        #expect(!gate.isAsking, "a confirmed Conduct closes the sheet")
        await gate.consentSheetDidClose()?.value
        #expect(await recorder.log == ["GET terms", "POST terms [\"conduct\"] shown-version", "pairing"])
        // Terms of Service are never recorded on the reader's behalf here.
        #expect(await recorder.accepted.allSatisfy { $0.documents == [.conduct] })
    }

    @Test("a stale Conduct version re-reads the status and waits for a new tap")
    func staleVersionRefetchesAndWaitsForANewTap() async throws {
        let mismatch = AppError.server(code: "terms_version_mismatch", message: "stale", requestId: "req-1")
        let recorder = ConductTermsRecorder(
            status: [.status(Fixture.status(version: "v1", conduct: true)), .status(Fixture.status(version: "v2", conduct: true))],
            accept: [.failure(mismatch), .status(Fixture.accepted)]
        )
        let gate = PairingConsentGate()
        await gate.perform(conduct: recorder.terms, pairing(recorder))
        await gate.agree()?.value

        #expect(gate.isAsking, "a 409 must not close the sheet")
        #expect(gate.conduct == .required(try conductBody("v2")), "the sheet must show the current version")
        #expect(await recorder.accepted == [try conductBody("v1")], "nothing is re-sent without a new tap")
        #expect(!gate.hasAgreed)
        #expect(!(await recorder.log.contains("pairing")))

        await gate.agree()?.value
        #expect(await recorder.accepted == [try conductBody("v1"), try conductBody("v2")])
        await gate.consentSheetDidClose()?.value
        #expect(await recorder.log.last == "pairing")
    }

    enum UnknownCase: String, CaseIterable, Sendable {
        case offline, notFound, serverError, missingFlag, missingVersion
        case stillRequiredAfterAgree, acceptFailed
    }

    @Test("an unknown or still-required status sends no pairing request", arguments: UnknownCase.allCases)
    func unknownStatusSendsNoPairingRequest(_ unknown: UnknownCase) async throws {
        let recorder: ConductTermsRecorder
        switch unknown {
        case .offline: recorder = ConductTermsRecorder(status: [.failure(.offline)])
        case .notFound: recorder = ConductTermsRecorder(status: [.failure(.notFound)])
        case .serverError:
            recorder = ConductTermsRecorder(status: [.failure(.server(code: "internal", message: "x", requestId: nil))])
        case .missingFlag: recorder = ConductTermsRecorder(status: [.status(Fixture.status(conduct: nil))])
        case .missingVersion: recorder = ConductTermsRecorder(status: [.status(Fixture.status(version: nil, conduct: true))])
        case .stillRequiredAfterAgree:
            recorder = ConductTermsRecorder(status: [.status(Fixture.required)], accept: [.status(Fixture.required)])
        case .acceptFailed:
            recorder = ConductTermsRecorder(status: [.status(Fixture.required)], accept: [.failure(.offline)])
        }
        let gate = PairingConsentGate()
        await gate.perform(conduct: recorder.terms, pairing(recorder))
        await gate.agree()?.value

        guard case .failed = gate.conduct else {
            Issue.record("\(unknown.rawValue): expected a held, retryable status, got \(gate.conduct)")
            return
        }
        #expect(!gate.conduct.allowsAgreement)
        #expect(gate.isAsking, "\(unknown.rawValue): the sheet must stay with Retry")
        #expect(!gate.hasAgreed)
        #expect(gate.agree() == nil, "\(unknown.rawValue): I Agree acted on an unknown status")
        #expect(gate.consentSheetDidClose() == nil)
        #expect(!(await recorder.log.contains("pairing")), "\(unknown.rawValue): a pairing request was sent")
    }

    @Test("a repository without a terms client fails closed")
    func repositoryDefaultFailsClosed() async throws {
        // FakeSocialRepository implements no terms calls: the protocol-extension
        // default answers, and it must read as unknown.
        let gate = PairingConsentGate()
        let log = ConductTermsRecorder(status: [.status(Fixture.accepted)])
        await gate.perform(conduct: PairingConductTerms(repository: FakeSocialRepository.loaded), pairing(log))
        guard case .failed = gate.conduct else {
            Issue.record("the default terms requirement read as \(gate.conduct)")
            return
        }
        #expect(gate.agree() == nil)
        gate.decline()
        #expect(gate.consentSheetDidClose() == nil)
        #expect(await log.log.isEmpty)
        await #expect(throws: ConductStatusUnavailable.self) { _ = try await FakeSocialRepository.loaded.fetchTermsStatus() }

        // So does a gate no screen supplied a source to.
        let bare = PairingConsentGate()
        await bare.perform(pairing(log))
        #expect(!bare.conduct.allowsAgreement)
        #expect(bare.agree() == nil)
    }

    @Test("an accepted Conduct leaves the pairing consent per presentation")
    func acceptedConductKeepsConsentPerPresentation() async throws {
        // Presentation 1 records Conduct.
        let recorder = ConductTermsRecorder(status: [.status(Fixture.required), .status(Fixture.accepted)])
        let first = PairingConsentGate()
        await first.perform(conduct: recorder.terms, pairing(recorder))
        await first.agree()?.value
        await first.consentSheetDidClose()?.value
        #expect(await recorder.log.filter { $0 == "pairing" }.count == 1)

        // Presentation 2: the server reports Conduct accepted, and the consent
        // sheet still asks. I Agree behaves as before the gate: no POST.
        let second = PairingConsentGate()
        await second.perform(conduct: recorder.terms, pairing(recorder))
        #expect(second.isAsking, "a recorded Conduct must never skip the consent sheet")
        #expect(second.conduct == .notRequired)
        #expect(await recorder.log.filter { $0 == "pairing" }.count == 1, "a later presentation sent without asking")
        #expect(second.agree() == nil, "with Conduct accepted, I Agree records consent at once")
        #expect(!second.isAsking)
        await second.consentSheetDidClose()?.value
        #expect(await recorder.accepted.count == 1, "an accepted Conduct was recorded again")
        #expect(await recorder.log.filter { $0 == "pairing" }.count == 2)

        // Decline in a third presentation still sends nothing.
        let third = PairingConsentGate()
        await third.perform(conduct: recorder.terms, pairing(recorder))
        third.decline()
        #expect(third.consentSheetDidClose() == nil)
        #expect(await recorder.log.filter { $0 == "pairing" }.count == 2)
    }

    @Test("a second pairing request while the sheet is up re-reads nothing and keeps one answer")
    func secondRequestWhileAskingKeepsOneAnswer() async throws {
        let recorder = ConductTermsRecorder(status: [.status(Fixture.required)])
        let gate = PairingConsentGate()
        await gate.perform(conduct: recorder.terms) { _ in await recorder.note("first request") }
        let posting = try #require(gate.agree(), "I Agree must send the Conduct acceptance")

        // The screen's pairing button is tapped again while the POST is in flight.
        await gate.perform(conduct: recorder.terms) { _ in await recorder.note("second request") }
        #expect(gate.isAsking)
        #expect(
            gate.conduct == .recording(try conductBody("shown-version")),
            "a second request restarted the Conduct check under the acceptance in flight"
        )
        await posting.value

        #expect(!gate.isAsking, "the confirmed Conduct closes the sheet")
        await gate.consentSheetDidClose()?.value
        #expect(
            await recorder.log == ["GET terms", "POST terms [\"conduct\"] shown-version", "second request"],
            "one status read, one acceptance, and only the latest request runs"
        )
    }

    @Test("both pairing screens hand their gate the session repository's Conduct source")
    func pairingScreensWireTheirConductSource() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SocialFeature")
        let walker = try #require(FileManager.default.enumerator(atPath: root.path))
        var scanned = 0
        var gateOwners: [String] = []
        var performCalls: [String: [String]] = [:]
        for case let relative as String in walker where relative.hasSuffix(".swift") {
            scanned += 1
            let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
            if text.contains("PairingConsentGate()") { gateOwners.append(relative) }
            for line in text.components(separatedBy: "\n")
            where line.range(of: #"\bconsent\.perform\b"#, options: .regularExpression) != nil {
                performCalls[relative, default: []].append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        #expect(scanned >= 50, "scanned only \(scanned) files")
        // A gate is built in exactly these two screens, and each hands it its
        // own repository's terms calls; a gate left without them fails closed.
        let expected = [
            "Views/Pairs/AcceptInviteView.swift": "consent.perform(conduct: PairingConductTerms(repository: model.profileRepository))",
            "Views/Pairs/InvitePairView.swift": "consent.perform(conduct: PairingConductTerms(repository: repository))",
        ]
        #expect(gateOwners.sorted() == expected.keys.sorted(), "gate owners: \(gateOwners)")
        #expect(performCalls.keys.sorted() == expected.keys.sorted(), "consent requests: \(performCalls)")
        for (screen, call) in expected {
            let calls = performCalls[screen] ?? []
            #expect(calls.count == 1, "\(screen): \(calls)")
            #expect(calls.allSatisfy { $0.contains(call) }, "\(screen) asks for consent without its Conduct source: \(calls)")
        }
    }

    @Test("LiveSocialRepository sends the terms GET and POST through its client")
    func liveRepositorySendsTermsThroughItsClient() async throws {
        // Body: `app/app/api/book/me/terms/route.test.ts` at backend f6c776d (GET 200 shape).
        let status = #"{"currentTermsVersion":"2026-10-01","terms":{"acceptedAt":null,"version":null},"conduct":{"acceptedAt":null,"version":null},"requiresTermsAcceptance":true,"requiresConductAcceptance":true}"#
        let client = await DeployedPairFixtures.client(["/book/me/terms": DeployedPairFixtures.body(status)])
        let repo = try DeployedPairFixtures.accepterRepository(client)

        let read = try await repo.fetchTermsStatus()
        #expect(read.requiresConductAcceptance == true)
        let body = try conductBody(try #require(read.currentTermsVersion))
        _ = try await repo.acceptTerms(body)

        let sent = await client.recordedEndpoints
        #expect(sent.map { "\($0.method.rawValue.uppercased()) \($0.path)" } == ["GET /book/me/terms", "POST /book/me/terms"])
        let posted = try #require(sent.last?.httpBody)
        let object = try #require(try JSONSerialization.jsonObject(with: posted) as? [String: Any])
        #expect(object["version"] as? String == "2026-10-01")
        #expect(object["documents"] as? [String] == ["conduct"])
    }
}
