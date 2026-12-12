import Foundation
import Testing
@testable import Networking

// WP-CONTRACT-02: prove the live Networking producers are mechanically compared
// against the backend route surface generated from and bound to the pinned
// backend revision (e8ed5bbd6, wave-8/DEPLOYED), and that every mechanical drift is truthfully
// recorded in the committed drift report — never silently claimed compatible.

private let pinnedBackendRevision = "e8ed5bbd634dac9eed99bfce19a3db7861c4cdf7"

// MARK: - Fixture models (decode only the fields these tests assert on)

private struct BackendRouteSurface: Decodable {
    let schemaVersion: String
    let backendRevision: String
    let revisionMatchesPin: Bool
    let deployedAssumption: String
    let routes: [Route]

    struct Route: Decodable {
        let routeTemplate: String
        let methods: [String: Method]
        struct Method: Decodable {
            let operationId: String
            let auth: String
            let successTransport: String
        }
    }

    static func load() throws -> Self {
        let url = contractRepositoryRoot()
            .appending(path: "contracts/native-ios/v1/backend-route-surface.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    struct Resolved {
        let method: String
        let route: String
        let auth: String
        let transport: String
    }

    func index() -> [String: Resolved] {
        var out: [String: Resolved] = [:]
        for route in routes {
            for (method, entry) in route.methods {
                out[entry.operationId] = Resolved(
                    method: method,
                    route: route.routeTemplate,
                    auth: entry.auth,
                    transport: entry.successTransport
                )
            }
        }
        return out
    }
}

private struct DriftReport: Decodable {
    let backendRevision: String
    let backendRevisionMatchesPin: Bool
    let undocumentedDriftCount: Int
    let mechanicalDriftCount: Int
    let resolvedLedgerDriftCount: Int
    let semanticFindingCount: Int
    let mechanicalDrifts: [Drift]
    let resolvedLedgerDrifts: [ResolvedDrift]
    let semanticRoutedFindings: [SemanticFinding]

    struct Drift: Decodable {
        let operationId: String
        let dimension: String
        let documented: Bool
    }

    struct ResolvedDrift: Decodable {
        let operationId: String
        let dimension: String
    }

    struct SemanticFinding: Decodable {
        let operationId: String
        let dimension: String
        let status: String
    }

    static func load() throws -> Self {
        let url = contractRepositoryRoot()
            .appending(path: "contracts/native-ios/v1/native-contract-drift-report.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

private struct DeploymentCompatibilityManifest: Decodable {
    let sourceRevisionInspected: String
    let deployedRevision: String
    let deployedAssumption: String
    let runtimeProbePerformed: Bool
    let contracts: [Contract]

    struct Contract: Decodable {
        let operationId: String
        let route: String
        let method: String
        let backend_revision: String
        let deployed_assumption: String
        let verified_at: String
    }

    static func load() throws -> Self {
        let url = contractRepositoryRoot()
            .appending(path: "contracts/native-ios/v1/deployment-compatibility-manifest.json")
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

/// Substitute `{param}` tokens in a backend route template with concrete sample
/// values so a live producer's concrete path can be compared structurally.
private func concreteBackendPath(_ template: String, _ substitutions: [String: String]) -> String {
    var path = template
    for (key, value) in substitutions {
        path = path.replacingOccurrences(of: "{\(key)}", with: value)
    }
    return path
}

@Suite("Native contract surface (e8ed5bbd6)")
struct NativeContractSurfaceTests {

    @Test("backend surface fixture is bound to the pinned revision")
    func surfaceBoundToPin() throws {
        let surface = try BackendRouteSurface.load()
        #expect(surface.schemaVersion == "chapterflow-backend-route-surface-v1")
        #expect(surface.backendRevision == pinnedBackendRevision)
        #expect(surface.revisionMatchesPin)
        #expect(surface.deployedAssumption == "deployed_equals_source_pin")
    }

    @Test("deployment-compatibility manifest records deployed == source pin, no probe")
    func deploymentManifest() throws {
        let manifest = try DeploymentCompatibilityManifest.load()
        #expect(manifest.sourceRevisionInspected == pinnedBackendRevision)
        #expect(manifest.deployedRevision == pinnedBackendRevision)
        #expect(manifest.deployedAssumption == "deployed_equals_source_pin")
        #expect(manifest.runtimeProbePerformed == false)
        for contract in manifest.contracts {
            #expect(contract.backend_revision == pinnedBackendRevision)
            #expect(contract.deployed_assumption == "deployed_equals_source_pin")
            #expect(!contract.verified_at.isEmpty)
            #expect(!contract.route.isEmpty)
            #expect(!contract.method.isEmpty)
        }
    }

    @Test("committed drift report has zero undocumented drift and the pin")
    func driftReportClean() throws {
        let report = try DriftReport.load()
        #expect(report.backendRevision == pinnedBackendRevision)
        #expect(report.backendRevisionMatchesPin)
        #expect(report.undocumentedDriftCount == 0)
        // WP-CONTRACT-03 closed the two notebook path drifts in the live
        // producers, so the comparison lane now reports them as resolved ledger
        // entries instead of reproducing them. W8-CONTRACT-REPIN retired
        // quiz-check.post from the bundle (no iOS producer since WP-CONTRACT-04),
        // so the lane no longer compares it and its ledger path drift is the
        // third resolved entry.
        #expect(report.mechanicalDriftCount == 0)
        #expect(report.resolvedLedgerDriftCount == 3)
        #expect(report.mechanicalDrifts.isEmpty)
        #expect(Set(report.resolvedLedgerDrifts.map(\.operationId))
            == ["notebook.delete", "notebook.patch", "quiz-check.post"])
        // 15, not 10: WP-CONTRACT-03, WP-AUDIO-02 and WP-AUDIO-OFFLINE-01 also
        // RECORDED the drifts they uncovered rather than papering over them.
        // The report carries
        // every non-mechanical ledger entry, open and closed alike, so this
        // count tracks what is written down, not what is still broken:
        //  • reading-sessions.post [idempotency] — OPEN against the backend,
        //    which performs an unconditional ADD and reads no Idempotency-Key
        //    (book-metrics-repo.ts:111);
        //  • audio-sessions.post [increment_source] — CLOSED in round 2: the
        //    AIFeature producer measures wall clock, not media position;
        //  • audio-sessions.post [durability] — CLOSED by WP-AUDIO-02 for the
        //    iOS half: MutationKind.listeningSession, its dispatch, and a
        //    hand-off that records every unaccepted increment durably;
        //  • audio-plan.get [offline_playback] — routed out of WP-AUDIO-02 and
        //    CLOSED by WP-AUDIO-OFFLINE-01, the package it was routed to, the
        //    way it was routed: the download path writes the plan record, the
        //    inventory sizes it, delete and the LRU reclaim it, and AIFeature
        //    only reads it through a protocol;
        //  • audio-plan.get [segment_identity] — UNCOVERED by that package and
        //    CLOSED by it, in the round after review returned the first: a
        //    downloaded segment's file and durable row are named after the
        //    audio OBJECT they came from, so a book's chapters no longer share
        //    one file for "summary". The first round failed closed on it
        //    instead, which was honest but left offline playback INERT for
        //    every multi-chapter book — the entry above would then have been
        //    closed over behaviour no user gets;
        //  • audio-plan.get [response_envelope] — CLOSED by W1-AUDIO-DOWNLOADS
        //    (CL-002): both consumers decode the raw plan the route sends;
        //  • audio-plan.get [response_field] — ADDED and CLOSED by
        //    W1-AUDIO-DOWNLOADS (CL-019): the segment role is the wire key
        //    `type`, which the client read as `kind`. 15 -> 16.
        #expect(report.semanticFindingCount == 16)
        let semanticKeys = Set(report.semanticRoutedFindings.map { "\($0.operationId)[\($0.dimension)]" })
        #expect(semanticKeys.contains("reading-sessions.post[idempotency]"))
        #expect(semanticKeys.contains("audio-sessions.post[increment_source]"))
        #expect(semanticKeys.contains("audio-sessions.post[durability]"))
        #expect(semanticKeys.contains("audio-plan.get[offline_playback]"))
        #expect(semanticKeys.contains("audio-plan.get[segment_identity]"))
        #expect(semanticKeys.contains("audio-plan.get[response_envelope]"))
        #expect(semanticKeys.contains("audio-plan.get[response_field]"))
        // Recorded status is asserted, not just presence: a routed entry that
        // is quietly flipped to closed must fail this test. The durability,
        // offline_playback and segment_identity entries are flipped here
        // DELIBERATELY, each by the package that owns the fix, and each carries
        // its closing evidence in the ledger — for the audio pair, a
        // production-shaped two-chapter download played offline, chapter by
        // chapter, out of the objects each chapter names. The reading-sessions
        // idempotency they depend on stays open because it is the backend's.
        let statuses = Dictionary(
            report.semanticRoutedFindings.map { ("\($0.operationId)[\($0.dimension)]", $0.status) },
            uniquingKeysWith: { first, _ in first }
        )
        #expect(statuses["reading-sessions.post[idempotency]"] == "open_routed")
        #expect(statuses["audio-sessions.post[increment_source]"] == "closed")
        #expect(statuses["audio-sessions.post[durability]"] == "closed")
        #expect(statuses["audio-plan.get[offline_playback]"] == "closed")
        #expect(statuses["audio-plan.get[segment_identity]"] == "closed")
        #expect(statuses["audio-plan.get[response_envelope]"] == "closed")
        #expect(statuses["audio-plan.get[response_field]"] == "closed")
        #expect(report.mechanicalDrifts.allSatisfy { $0.documented })
    }

    @Test("correct Networking producers structurally match the backend route")
    func correctProducersMatchBackend() throws {
        let backend = try BackendRouteSurface.load().index()

        // notebook.get — GET /book/me/notebook (path + method aligned)
        let getNotebook = Endpoints.getNotebook(bookId: "book-1", chapter: 1)
        let getInfo = try #require(backend["notebook.get"])
        #expect(getNotebook.method.rawValue == getInfo.method)
        #expect(getNotebook.path == concreteBackendPath(getInfo.route, [:]))

        // notebook.post — POST /book/me/notebook
        let postNotebook = try Endpoints.postNotebookEntry(
            NotebookEntryRequest(
                bookId: "book-1",
                chapterId: "ch-1",
                chapterNumber: 1,
                type: "highlight",
                snippet: "a passage",
                color: "yellow",
                anchor: NotebookEntryRequest.Anchor(
                    variantKey: "core", toneKey: "plain", blockIndex: 0,
                    blockType: "paragraph", startChar: 0, endChar: 9, snippet: "a passage"
                )
            )
        )
        let postInfo = try #require(backend["notebook.post"])
        #expect(postNotebook.method.rawValue == postInfo.method)
        #expect(postNotebook.path == concreteBackendPath(postInfo.route, [:]))

        // ask-book.post — POST /book/books/{bookId}/ask (path/method correct;
        // the response-transport SSE drift is a routed semantic finding).
        let ask = try Endpoints.askBook(bookId: "book-1", question: "why?")
        let askInfo = try #require(backend["ask-book.post"])
        #expect(ask.method.rawValue == askInfo.method)
        #expect(ask.path == concreteBackendPath(askInfo.route, ["bookId": "book-1"]))
        #expect(askInfo.transport == "sse_stream")

        // audio-plan.get — GET /book/books/{bookId}/chapters/{chapterNumber}/audio
        let audio = Endpoints.getAudioPlan(bookId: "book-1", chapterNumber: 2)
        let audioInfo = try #require(backend["audio-plan.get"])
        #expect(audio.method.rawValue == audioInfo.method)
        #expect(audio.path == concreteBackendPath(
            audioInfo.route, ["bookId": "book-1", "chapterNumber": "2"]
        ))
        #expect(audioInfo.transport == "raw_json_body")
    }

    // WP-CONTRACT-03 flipped the two assertions below. They previously pinned the
    // BUG — `del.path != backendRoute` and `patch.path != backendRoute` — which
    // made the drift permanent by contract. The backend has no
    // `/book/me/notebook/{entryId}` route at all: DELETE reads `?id=`
    // (app/app/api/book/me/notebook/route.ts:244-249) and PATCH reads a body
    // `highlightId` (route.ts:226), both on the collection path. The producers
    // now match, so the expectations pin the CORRECT behaviour and additionally
    // assert the drift is no longer recorded as open.
    @Test("notebook delete/patch producers match the deployed route and the drift is closed")
    func notebookMutationProducersMatchBackend() throws {
        let backend = try BackendRouteSurface.load().index()
        let report = try DriftReport.load()
        let documentedPathDrifts = Set(
            report.mechanicalDrifts.filter { $0.dimension == "path" }.map(\.operationId)
        )

        // notebook.delete — DELETE /book/me/notebook?id=<bare highlight id>.
        let del = Endpoints.deleteNotebookEntry(entryId: "highlight:entry-1")
        let delInfo = try #require(backend["notebook.delete"])
        #expect(del.method.rawValue == delInfo.method)
        #expect(del.path == concreteBackendPath(delInfo.route, [:]))
        #expect(del.query == [URLQueryItem(name: "id", value: "entry-1")])
        #expect(!documentedPathDrifts.contains("notebook.delete"))

        // notebook.patch — PATCH /book/me/notebook with highlightId in the body.
        let patch = try Endpoints.patchNotebookEntry(
            entryId: "highlight:entry-1", body: NotebookUpdateRequest(color: "yellow")
        )
        let patchInfo = try #require(backend["notebook.patch"])
        #expect(patch.method.rawValue == patchInfo.method)
        #expect(patch.path == concreteBackendPath(patchInfo.route, [:]))
        #expect(!documentedPathDrifts.contains("notebook.patch"))
    }

    @Test("notebook DELETE response decodes the backend { deleted } envelope")
    func deleteResponseDecodes() throws {
        let data = Data(#"{"deleted":true}"#.utf8)
        let decoded = try JSONCoding.decoder.decode(NotebookDeleteResponse.self, from: data)
        #expect(decoded.deleted == true)
    }

    // Flipped by WP-CONTRACT-03: this previously asserted that decoding the REAL
    // backend body must FAIL, pinning the response_envelope drift as the
    // contract. `POST /me/notebook` returns `{ entry: NotebookEntry }` with HTTP
    // 201 (route.ts:216) and the entry id is namespaced `highlight:<uuid>`
    // (notebook-highlights-core.ts:226), so the deployed body must decode and
    // yield the bare id that DELETE/PATCH key on.
    @Test("notebook POST response decodes the deployed { entry } envelope")
    func postResponseDecodesDeployedEnvelope() throws {
        let backendBody = Data(#"{"entry":{"id":"highlight:abc","type":"highlight"}}"#.utf8)
        let decoded = try JSONCoding.decoder.decode(NotebookCreateResponse.self, from: backendBody)
        #expect(decoded.entry.id == "highlight:abc")
        #expect(decoded.highlightId == "abc")

        // The stale iOS-only `{ entryId }` shape is no longer a valid success body.
        let staleBody = Data(#"{"entryId":"abc"}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONCoding.decoder.decode(NotebookCreateResponse.self, from: staleBody)
        }
    }
}
