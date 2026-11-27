import CoreKit
import Foundation
import Testing
@testable import Networking

/// NL-app-store-submission-09 / OD-20: the shared wire layer for
/// `GET`/`POST /book/me/terms` (red-team targets G and I).
///
/// Fixtures are the deployed route's own contract fixtures, copied from the
/// backend at `f6c776d90363d6d940f8228624dbac67d99e5aec`,
/// `app/app/api/book/me/terms/route.test.ts`:
/// - `TERMS_GET_FIXTURE` (:231-237) and the POST 200 body (:331-337), with
///   `LEGAL_TERMS_VERSION` resolved to its value at that revision
///   (`lib/legal-entity.ts` :29) and the POST's `acceptedAt` (the write's own
///   instant there) fixed. The version appears only here, as fixture data: the
///   app reads it from the status it shows.
/// - `TERMS_POST_REQUEST_FIXTURE` (:239).
@Suite("Terms acceptance wire layer")
struct TermsAcceptanceTests {

    // route.test.ts :231-237 (terms.get fixture)
    private static let getFixture = Data("""
    {"currentTermsVersion":"2026-10-01",\
    "terms":{"acceptedAt":"2026-06-12T09:00:00.000Z","version":"2026-10-01"},\
    "conduct":{"acceptedAt":null,"version":null},\
    "requiresTermsAcceptance":false,"requiresConductAcceptance":true}
    """.utf8)

    // route.test.ts :331-337 (terms.post 200: the GET shape, both recorded)
    private static let postFixture = Data("""
    {"currentTermsVersion":"2026-10-01",\
    "terms":{"acceptedAt":"2026-11-01T10:00:00.000Z","version":"2026-10-01"},\
    "conduct":{"acceptedAt":"2026-11-01T10:00:00.000Z","version":"2026-10-01"},\
    "requiresTermsAcceptance":false,"requiresConductAcceptance":false}
    """.utf8)

    private func decode(_ data: Data) throws -> TermsAcceptanceStatus {
        try JSONCoding.decoder.decode(TermsAcceptanceStatus.self, from: data)
    }

    // MARK: - Target I: keys, method, path

    @Test("the deployed GET fixture decodes with every key the route sends")
    func getFixtureDecodes() throws {
        let status = try decode(Self.getFixture)
        #expect(status.currentTermsVersion == "2026-10-01")
        #expect(status.terms == TermsDocumentRecord(acceptedAt: "2026-06-12T09:00:00.000Z", version: "2026-10-01"))
        #expect(status.conduct == TermsDocumentRecord(acceptedAt: nil, version: nil))
        #expect(status.requiresTermsAcceptance == false)
        #expect(status.requiresConductAcceptance == true)
        #expect(status.decision(for: [.terms, .conduct]) == .required(
            try #require(TermsAcceptanceBody(version: "2026-10-01", documents: [.conduct]))
        ))
        #expect(status.decision(for: [.terms]) == .confirmed)
    }

    @Test("the deployed POST 200 fixture confirms both documents")
    func postFixtureConfirms() throws {
        let status = try decode(Self.postFixture)
        #expect(status.decision(for: [.terms, .conduct]) == .confirmed)
        #expect(status.decision(for: [.conduct]) == .confirmed)
    }

    @Test("the terms producers are GET and POST /book/me/terms with the route's request body")
    func endpointsMatchTheRoute() throws {
        let get = Endpoints.getTermsStatus()
        #expect(get.method == .get)
        #expect(get.path == "/book/me/terms")
        #expect(get.httpBody == nil)
        #expect(get.requiresAuth)

        // route.test.ts :239, TERMS_POST_REQUEST_FIXTURE
        let body = try #require(TermsAcceptanceBody(version: "2026-10-01", documents: [.conduct, .terms]))
        let post = try Endpoints.postTermsAcceptance(body)
        #expect(post.method == .post)
        #expect(post.path == "/book/me/terms")
        #expect(post.requiresAuth)
        let sentData = try #require(post.httpBody)
        let sent = try #require(try JSONSerialization.jsonObject(with: sentData) as? [String: Any])
        #expect(Set(sent.keys) == ["version", "documents"])
        #expect(sent["version"] as? String == "2026-10-01")
        #expect(sent["documents"] as? [String] == ["terms", "conduct"], "Terms before Conduct, whatever the call order")
    }

    // MARK: - Target G: fail-closed decision

    @Test("a missing flag is unknown, never 'not required'")
    func missingFlagIsUnknown() throws {
        let noFlags = try decode(Data(#"{"currentTermsVersion":"v"}"#.utf8))
        #expect(noFlags.requiresTermsAcceptance == nil)
        #expect(noFlags.requiresConductAcceptance == nil)
        #expect(noFlags.decision(for: [.terms, .conduct]) == .unknown)
        #expect(noFlags.decision(for: [.conduct]) == .unknown)

        let conductMissing = try decode(Data(#"{"currentTermsVersion":"v","requiresTermsAcceptance":false}"#.utf8))
        #expect(conductMissing.decision(for: [.terms]) == .confirmed)
        #expect(conductMissing.decision(for: [.terms, .conduct]) == .unknown)
        #expect(conductMissing.decision(for: [.conduct]) == .unknown)

        let empty = try decode(Data("{}".utf8))
        #expect(empty.decision(for: [.terms, .conduct]) == .unknown)
    }

    @Test("a required document without a usable version is unknown, and nothing is ever confirmed for no documents")
    func requiredWithoutVersionIsUnknown() throws {
        for version in [nil, "", "   "] as [String?] {
            let status = TermsAcceptanceStatus(
                currentTermsVersion: version,
                requiresTermsAcceptance: true,
                requiresConductAcceptance: false
            )
            #expect(status.decision(for: [.terms, .conduct]) == .unknown)
        }
        let nothingRequired = TermsAcceptanceStatus(
            currentTermsVersion: "v",
            requiresTermsAcceptance: false,
            requiresConductAcceptance: false
        )
        #expect(nothingRequired.decision(for: []) == .unknown)
        #expect(nothingRequired.decision(for: [.terms, .conduct]) == .confirmed)
    }

    @Test("a required decision names exactly the still-required documents at the shown version")
    func requiredDecisionNamesOnlyTheRequiredDocuments() throws {
        let both = TermsAcceptanceStatus(currentTermsVersion: "shown", requiresTermsAcceptance: true, requiresConductAcceptance: true)
        guard case .required(let request) = both.decision(for: [.conduct, .terms]) else {
            Issue.record("both required must be a required decision")
            return
        }
        #expect(request.version == "shown")
        #expect(request.documents == [.terms, .conduct])

        // A Conduct-only gate never records Terms on the reader's behalf.
        guard case .required(let conductOnly) = both.decision(for: [.conduct]) else {
            Issue.record("conduct required must be a required decision")
            return
        }
        #expect(conductOnly.documents == [.conduct])
    }

    @Test("the request body cannot express what the route rejects with 400")
    func bodyRejectsInvalidRequests() {
        #expect(TermsAcceptanceBody(version: "", documents: [.terms]) == nil)
        #expect(TermsAcceptanceBody(version: "v", documents: []) == nil)
        #expect(TermsAcceptanceBody(version: "v", documents: [.conduct, .conduct])?.documents == [.conduct])
    }

    @Test("only the route's 409 code is a version mismatch")
    func versionMismatchIsTheRoute409Only() {
        let mismatch = AppError.server(code: "terms_version_mismatch", message: "updated", requestId: "r")
        #expect(TermsAcceptanceBody.isVersionMismatch(mismatch))
        #expect(!TermsAcceptanceBody.isVersionMismatch(AppError.server(code: "internal", message: "", requestId: nil)))
        #expect(!TermsAcceptanceBody.isVersionMismatch(AppError.notFound))
        #expect(!TermsAcceptanceBody.isVersionMismatch(AppError.offline))
    }
}
