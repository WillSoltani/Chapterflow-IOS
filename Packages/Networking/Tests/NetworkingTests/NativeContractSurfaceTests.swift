import Foundation
import Testing
@testable import Networking

// WP-CONTRACT-02: prove the live Networking producers are mechanically compared
// against the backend route surface generated from and bound to the pinned
// backend revision (ef6f6a7ee), and that every mechanical drift is truthfully
// recorded in the committed drift report — never silently claimed compatible.

private let pinnedBackendRevision = "ef6f6a7eea4fcba14c676e135b5567c77b911a64"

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
    let semanticFindingCount: Int
    let mechanicalDrifts: [Drift]

    struct Drift: Decodable {
        let operationId: String
        let dimension: String
        let documented: Bool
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

@Suite("Native contract surface (ef6f6a7ee)")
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
        #expect(report.mechanicalDriftCount == 3)
        #expect(report.semanticFindingCount == 6)
        #expect(report.mechanicalDrifts.allSatisfy { $0.documented })
    }

    @Test("correct Networking producers structurally match the backend route")
    func correctProducersMatchBackend() throws {
        let backend = try BackendRouteSurface.load().index()

        // notebook.get — GET /book/me/notebook (path + method aligned)
        let getNotebook = Endpoints.getNotebook(bookId: "book-1", chapterId: "1")
        let getInfo = try #require(backend["notebook.get"])
        #expect(getNotebook.method.rawValue == getInfo.method)
        #expect(getNotebook.path == concreteBackendPath(getInfo.route, [:]))

        // notebook.post — POST /book/me/notebook
        let postNotebook = try Endpoints.postNotebookEntry(
            NotebookEntryRequest(bookId: "book-1", chapterId: "1", type: "highlight")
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

    @Test("drifted notebook producers do NOT match backend and the drift is recorded")
    func driftedProducersAreRecordedNotHidden() throws {
        let backend = try BackendRouteSurface.load().index()
        let report = try DriftReport.load()
        let documentedPathDrifts = Set(
            report.mechanicalDrifts.filter { $0.dimension == "path" }.map(\.operationId)
        )

        // notebook.delete — live producer still puts the id in the PATH, but the
        // backend route has no {entryId} segment (it reads ?id=). The producer
        // therefore mismatches, and that mismatch MUST be a documented drift.
        let del = Endpoints.deleteNotebookEntry(entryId: "entry-1")
        let delInfo = try #require(backend["notebook.delete"])
        #expect(del.method.rawValue == delInfo.method)
        #expect(del.path != concreteBackendPath(delInfo.route, [:]))
        #expect(documentedPathDrifts.contains("notebook.delete"))

        // notebook.patch — same shape: id in the path vs backend body highlightId.
        let patch = try Endpoints.patchNotebookEntry(
            entryId: "entry-1", body: NotebookUpdateRequest(content: "x")
        )
        let patchInfo = try #require(backend["notebook.patch"])
        #expect(patch.method.rawValue == patchInfo.method)
        #expect(patch.path != concreteBackendPath(patchInfo.route, [:]))
        #expect(documentedPathDrifts.contains("notebook.patch"))
    }

    @Test("notebook DELETE response decodes the backend { deleted } envelope")
    func deleteResponseDecodes() throws {
        let data = Data(#"{"deleted":true}"#.utf8)
        let decoded = try JSONCoding.decoder.decode(NotebookDeleteResponse.self, from: data)
        #expect(decoded.deleted == true)
    }

    @Test("notebook POST response drift is provable: backend { entry } != iOS { entryId }")
    func postResponseDriftIsProvable() throws {
        // Backend POST /me/notebook returns { entry: NotebookEntry } (201), which
        // has no top-level entryId. Decoding it into the current
        // NotebookCreateResponse MUST fail — the recorded response_envelope drift.
        let backendBody = Data(#"{"entry":{"id":"highlight:abc","type":"highlight"}}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONCoding.decoder.decode(NotebookCreateResponse.self, from: backendBody)
        }
        // The stale iOS shape still decodes its own (drifted) contract.
        let iosBody = Data(#"{"entryId":"abc"}"#.utf8)
        let decoded = try JSONCoding.decoder.decode(NotebookCreateResponse.self, from: iosBody)
        #expect(decoded.entryId == "abc")
    }
}
