import AuthKit
import CoreKit
import EngagementFeature
import Foundation
import Models
import Networking
import os
import Persistence
@testable import SocialFeature
import SwiftUI
import Testing
@testable import AppFeature

/// W2-SOCIAL-SURFACES (CL-114, invariants 9 and 10; red-team I and O): the
/// chapter sheet's reflections part, built at the composition root.
///
/// Each test stands up the REAL production graph (`DefaultSessionScopeFactory`
/// behind `AppModel`'s session coordinator) over the REAL networking stack, whose
/// only protocol class is ``ReflectionsSeamServer``: a W1-BE-NOTEBOOK
/// reflections route per account. The built part is read back out of the
/// `AnyView` the builder returns, so what is asserted is what the sheet draws.
@Suite("Social surfaces composition (CL-114)")
@MainActor
struct SocialSurfacesCompositionTests {

    /// Target I (type). The seam's closure type, spelled out: a builder of any
    /// other type no longer compiles here, and none is vended signed out.
    @Test("the builder has the seam's closure type, and none exists without a scope")
    func builderHasTheSeamClosureType() async throws {
        let harness = try await ReflectionsSeamHarness.signedIn()
        defer { harness.cleanUp() }
        let builder: (
            @MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView
        )? = harness.coordinator.socialReflectionsPartBuilder
        #expect(builder != nil)

        #expect(makeTestAppModel().sessionCoordinator.socialReflectionsPartBuilder == nil)
    }

    /// Target I (wiring). The part is built over the session scope's own
    /// repository (never one the builder makes), for exactly the book, chapter
    /// and examples it was handed, and each call builds its own part.
    @Test("the builder uses the session's repository and the examples it is given")
    func chapterReflectionsBuilderUsesSessionRepositoryAndGivenExamples() async throws {
        let harness = try await ReflectionsSeamHarness.signedIn()
        defer { harness.cleanUp() }
        let builder = try #require(harness.coordinator.socialReflectionsPartBuilder)
        let scopeRepository = try #require(harness.model.activeSessionScope?.graph?.socialRepository)

        let part = try #require(builtPart(builder(SeamWire.bookId, SeamWire.chapter, SeamWire.examples)))
        #expect(part.repository as AnyObject === scopeRepository as AnyObject)
        #expect(part.repository as AnyObject === harness.coordinator.socialRepository as AnyObject)
        #expect(part.bookId == SeamWire.bookId)
        #expect(part.chapterN == SeamWire.chapter)
        #expect(part.examples.map(\.exampleId) == SeamWire.examples.map(\.exampleId))
        #expect(part.composableExamples.map(\.id) == ["ex-cue-1", "ex-cue-2"])

        let other = try #require(builtPart(builder(SeamWire.bookId, 4, [])))
        #expect(other !== part)
        #expect(other.chapterN == 4)
        #expect(other.examples.isEmpty)
        #expect(other.repository as AnyObject === scopeRepository as AnyObject)
    }

    /// Target O. Account A saves a reflection, leaves one pending and a draft
    /// open. After the switch, a part built for B (by a builder obtained under A
    /// or under B) shows none of it, and while no scope is active nothing is
    /// built at all.
    @Test("after an account switch the part shows nothing of the previous account")
    func accountSwitchShowsNothingOfThePreviousAccount() async throws {
        let harness = try await ReflectionsSeamHarness.signedIn(failingExamples: ["ex-cue-2"])
        defer { harness.cleanUp() }
        let builderA = try #require(harness.coordinator.socialReflectionsPartBuilder)
        let scopeA = try #require(harness.model.activeScopeInstanceID)
        let viewA = builderA(SeamWire.bookId, SeamWire.chapter, SeamWire.examples)
        #expect(scopeTag(of: viewA) == scopeA)
        let partA = try #require(builtPart(viewA))
        await partA.load()

        #expect(partA.startComposing(exampleId: "ex-cue-1"))
        partA.draftText = "Account A's saved reflection on the cue."
        await partA.submitReflection()
        #expect(partA.rows(for: "ex-cue-1").map(\.status) == [.saved])
        #expect(partA.startComposing(exampleId: "ex-cue-2"))
        partA.draftText = "Account A's reflection the server failed to store."
        await partA.submitReflection()
        #expect(partA.rows(for: "ex-cue-2").map(\.status) == [.notSavedYet])
        #expect(partA.startComposing(exampleId: "ex-cue-1"))
        partA.draftText = "Account A's unsent draft, never to be seen by B."

        await harness.model.signOut()
        #expect(harness.coordinator.socialReflectionsPartBuilder == nil)
        #expect(builtPart(builderA(SeamWire.bookId, SeamWire.chapter, SeamWire.examples)) == nil)

        try await harness.signIn(subject: "seam-b-\(UUID().uuidString)")
        let scopeB = try #require(harness.model.activeScopeInstanceID)
        #expect(scopeB != scopeA)
        let builderB = try #require(harness.coordinator.socialReflectionsPartBuilder)
        for builder in [builderA, builderB] {
            let viewB = builder(SeamWire.bookId, SeamWire.chapter, SeamWire.examples)
            #expect(scopeTag(of: viewB) == scopeB, "the part must not keep the previous scope's identity")
            let partB = try #require(builtPart(viewB))
            #expect(partB !== partA)
            #expect(partB.repository as AnyObject !== partA.repository as AnyObject)
            await partB.load()
            #expect(partB.historyPhase == .loaded)
            #expect(partB.serverReflections.isEmpty)
            #expect(partB.localItems.isEmpty)
            #expect(partB.composableExamples.allSatisfy { partB.rows(for: $0.id).isEmpty })
            #expect(partB.otherRows.isEmpty)
            #expect(partB.composingExampleId == nil)
            #expect(partB.startComposing(exampleId: "ex-cue-1"))
            #expect(partB.draftText.isEmpty, "A's draft is visible under B")
        }
    }

    // MARK: - wiring[2]: the reader cover passes the builder to the sheet

    /// The wiring itself (WAVE_PLAN wiring[2], CL-114). `ReadingFlowView`'s
    /// `reflections:` defaults to `nil`, so a reader cover built without the
    /// argument still compiles and silently draws no reflections part. This
    /// pins the argument where the cover builds the reader: between the
    /// `.fullScreenCover(` that builds `ReadingFlowView(` and its `#endif`
    /// there must be exactly one. Removing the argument fails it.
    @Test("the reader cover passes the session's reflections builder to the chapter sheet exactly once")
    func readerCoverPassesTheReflectionsBuilderOnce() throws {
        let root = try String(contentsOf: Self.appFeatureSources.appending(path: "AppRootView.swift"), encoding: .utf8)
        let reader = try #require(root.range(of: "ReadingFlowView("), "AppRootView no longer builds the reader")
        let cover = try #require(
            root.range(of: ".fullScreenCover(", options: .backwards, range: root.startIndex..<reader.lowerBound),
            "the reader is not built inside a .fullScreenCover"
        )
        let coverEnd = try #require(root.range(of: "#endif", range: reader.upperBound..<root.endIndex))
        let wires = root[cover.lowerBound..<coverEnd.lowerBound]
            .components(separatedBy: "reflections: model.sessionCoordinator.socialReflectionsPartBuilder").count - 1
        #expect(wires == 1, "the reader cover passes the reflections builder \(wires) time(s), not exactly once")
    }

    /// What the wired argument draws. With an active scope, the chapter sheet
    /// given the coordinator's builder (the expression the reader cover passes)
    /// draws the reflections part, built over the session's repository for the
    /// request's book and chapter; once the scope ends the builder is gone and
    /// the sheet draws no part at all. The sheet's own models come from a mock
    /// client: this harness builds no engagement surfaces, and the parts depend
    /// only on the reflections argument.
    @Test("with an active scope the connected chapter sheet draws the reflections part")
    func connectedSheetDrawsTheReflectionsPartWithAnActiveScope() async throws {
        let harness = try await ReflectionsSeamHarness.signedIn()
        defer { harness.cleanUp() }
        let client = MockAPIClient()
        let entry = ChapterApplyEntry(
            hub: ChapterApplyHub(
                scenarioRepository: ScenarioRepository(apiClient: client),
                commitments: CommitmentsModel(repository: CommitmentRepository(apiClient: client))
            ),
            reporter: CommunityScenarioReporter(repository: harness.coordinator.socialRepository)
        )
        let request = ChapterApplyRequest(bookId: SeamWire.bookId, chapterNumber: SeamWire.chapter, examples: SeamWire.examples)

        let builder = try #require(harness.coordinator.socialReflectionsPartBuilder)
        let host = ChapterApplyHostView(request: request, entry: entry, reflections: builder)
        #expect(host.parts == [.commitment, .scenarios, .reflections])
        let drawn = try #require(host.reflections)
        let part = try #require(builtPart(drawn(request.bookId, request.chapterNumber, request.examples)))
        #expect(part.repository as AnyObject === harness.coordinator.socialRepository as AnyObject)
        #expect(part.bookId == SeamWire.bookId)
        #expect(part.chapterN == SeamWire.chapter)

        await harness.model.signOut()
        let signedOut = ChapterApplyHostView(
            request: request, entry: entry, reflections: harness.coordinator.socialReflectionsPartBuilder
        )
        #expect(signedOut.parts == [.commitment, .scenarios])
    }

    private static var appFeatureSources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
    }
}

// MARK: - Reading the built part back

/// The reflections model inside the view a builder returned, or `nil` when it
/// built no part. Found by walking the view value, so a part wrapped in more
/// modifiers is still found.
@MainActor
private func builtPart(_ view: AnyView) -> ReflectionsModel? {
    firstDescendant(ReflectionsModel.self, in: view, depth: 0)
}

private func firstDescendant<T>(
    _ type: T.Type,
    in value: Any,
    depth: Int,
    skipping skip: (Any) -> Bool = { _ in false }
) -> T? {
    if let match = value as? T { return match }
    guard depth < 12, !skip(value) else { return nil }
    var mirror: Mirror? = Mirror(reflecting: value)
    while let current = mirror {
        for child in current.children {
            if let found = firstDescendant(type, in: child.value, depth: depth + 1, skipping: skip) { return found }
        }
        mirror = current.superclassMirror
    }
    return nil
}

/// The identity (`.id`) the builder gave the part: the scope instance. The
/// part itself is not searched, so a UUID inside its model cannot answer.
@MainActor
private func scopeTag(of view: AnyView) -> UUID? {
    firstDescendant(UUID.self, in: view, depth: 0, skipping: { $0 is ReflectionsView })
}

// MARK: - The production graph, per account

private enum SeamWire {
    static let bookId = "atomic-habits"
    static let chapter = 3
    static let path = "/book/me/reflections/atomic-habits/3"
    /// Two examples with ids and one without (`ResolvedChapter.swift:103`).
    static let examples = [example("ex-cue-1"), example("ex-cue-2"), example(nil)]

    static func example(_ id: String?) -> ResolvedExample {
        ResolvedExample(
            exampleId: id, title: id, scenario: "A scenario.", whatToDo: [], whyItMatters: "",
            contexts: [], category: nil
        )
    }
}

@MainActor
private final class ReflectionsSeamHarness {
    let model: AppModel
    let session: SessionManager
    private var namespaces: [String] = []
    private let persistenceRoot: URL
    var coordinator: SessionCoordinator { model.sessionCoordinator }

    private init(model: AppModel, session: SessionManager, persistenceRoot: URL) {
        self.model = model
        self.session = session
        self.persistenceRoot = persistenceRoot
    }

    /// A signed-in account over the real graph; its reflections route fails
    /// to store `failingExamples` with a 500.
    static func signedIn(failingExamples: Set<String> = []) async throws -> ReflectionsSeamHarness {
        let subject = "seam-a-\(UUID().uuidString)"
        let token = seamBearer(subject: subject)
        ReflectionsSeamServer.register(token: token, failing: failingExamples)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: seamTokens(token)),
            refresher: StubTokenRefresher(),
            hermeticIdentity: try seamIdentity(subject)
        )
        let config = makeTestValidatedConfig()
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-social-seam-\(UUID().uuidString)")
        let factory = DefaultSessionScopeFactory(
            config: config,
            apiClientFactory: LiveAPIClientFactory(
                config: config.value,
                session: ReflectionsSeamServer.session(),
                observer: NoopAPIClientObserver()
            ),
            session: session,
            persistenceLoader: InMemoryAccountPersistenceLoader(root: root),
            reachability: ReachabilityService(),
            backgroundBroker: SessionBackgroundWorkBroker()
        )
        let model = makeTestAppModel(session: session, scopeBuilder: { try await factory.make(context: $0) })
        let harness = ReflectionsSeamHarness(model: model, session: session, persistenceRoot: root)
        await model.reconcileCurrentSession()
        try harness.recordActiveNamespace()
        return harness
    }

    /// Signs `subject` in on the same device after a sign-out.
    func signIn(subject: String) async throws {
        let token = seamBearer(subject: subject)
        ReflectionsSeamServer.register(token: token, failing: [])
        try session.establishHermeticSession(identity: try seamIdentity(subject), tokens: seamTokens(token))
        await model.reconcileCurrentSession()
        try recordActiveNamespace()
    }

    private func recordActiveNamespace() throws {
        let scope = try #require(model.activeSessionScope)
        #expect(model.hasActiveMatchingSessionScope)
        namespaces.append(scope.context.storageNamespace)
    }

    /// Removes the account outboxes and stores these tests created.
    func cleanUp() {
        try? FileManager.default.removeItem(at: persistenceRoot)
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ) else { return }
        for namespace in namespaces {
            try? FileManager.default.removeItem(
                at: support.appending(path: "com.chapterflow/accounts/\(namespace)", directoryHint: .isDirectory)
            )
        }
    }

}

private func seamIdentity(_ subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(subject: subject, username: "Reader", email: nil, source: .cognitoUserPool))
}

private func seamTokens(_ idToken: String) -> StoredTokens {
    StoredTokens(
        idToken: idToken,
        accessToken: "access-\(UUID().uuidString)",
        refreshToken: "refresh-\(UUID().uuidString)",
        expiresAt: Date().addingTimeInterval(3_600)
    )
}

/// An unsigned JWT whose `sub` is `subject`: the live stack sends the id
/// token as the bearer only when its `sub` is the scope's account.
private func seamBearer(subject: String) -> String {
    func encoded(_ json: String) -> String {
        Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return encoded(#"{"alg":"none","typ":"JWT"}"#) + "."
        + encoded(#"{"sub":"\#(subject)","name":"Reader"}"#) + ".unsigned"
}

/// The W1-BE-NOTEBOOK reflections route, one server state per account (keyed
/// by the bearer token). Shapes are the W1 contract the brief quotes
/// (W2-SOCIAL-SURFACES.md "Contracts"; backend base e2326db,
/// `app/app/api/book/me/reflections/[bookId]/[chapterNumber]/route.ts`): GET
/// `{reflections:[…]}`; POST `{exampleId, reflectionText}` answered with the
/// award keys plus `reflection`, the stored item; a 500 `server_error` envelope
/// for an example registered as failing. Every other route is a 404 envelope.
private final class ReflectionsSeamServer: URLProtocol, @unchecked Sendable {
    // `@unchecked`: URLProtocol instances are created and driven by the URL
    // loading system; the only shared state is `accounts`, guarded by its lock.
    private struct Account {
        var stored: [String: String] = [:]
        var failing: Set<String>
    }

    private static let accounts = OSAllocatedUnfairLock(initialState: [String: Account]())

    static func register(token: String, failing: Set<String>) {
        accounts.withLock { $0[token] = Account(failing: failing) }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReflectionsSeamServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let token = request.value(forHTTPHeaderField: "Authorization")?
            .replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let (status, body) = Self.answer(
            token: token,
            method: request.httpMethod ?? "GET",
            path: url.path,
            body: Self.body(of: request)
        )
        if let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func answer(token: String, method: String, path: String, body: Data?) -> (Int, Data) {
        let notFound = (404, Data(#"{"error":{"code":"not_found","message":"Not found.","requestId":"seam"}}"#.utf8))
        guard path.hasSuffix(SeamWire.path) else { return notFound }
        return accounts.withLock { accounts -> (Int, Data) in
            guard var account = accounts[token] else { return notFound }
            if method == "GET" {
                let items = account.stored.keys.sorted().map { item(exampleId: $0, text: account.stored[$0] ?? "") }
                return (200, json(["reflections": items]))
            }
            let request = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            guard let exampleId = request?["exampleId"] as? String,
                  let text = request?["reflectionText"] as? String else { return notFound }
            if account.failing.contains(exampleId) {
                return (500, Data(#"{"error":{"code":"server_error","message":"An unexpected server error occurred.","requestId":"seam"}}"#.utf8))
            }
            account.stored[exampleId] = text
            accounts[token] = account
            return (200, json([
                "awarded": true, "amount": 5, "alreadyClaimed": false, "reason": NSNull(), "balance": 105,
                "reflection": item(exampleId: exampleId, text: text),
            ]))
        }
    }

    private static func item(exampleId: String, text: String) -> [String: Any] {
        [
            "reflectionId": "\(SeamWire.bookId):\(SeamWire.chapter):\(exampleId)", "bookId": SeamWire.bookId,
            "chapterN": SeamWire.chapter, "exampleId": exampleId, "text": text,
            "createdAt": "2026-10-01T12:00:00.000Z", "updatedAt": "2026-10-01T12:00:00.000Z",
            "feedbackText": NSNull(),
        ]
    }

    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// The request body, which URLSession may hand over as a stream.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
