import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import ReaderFeature

/// W3-NOTEBOOK red-team E and F (CL-015, Invariants 6-7).
///
/// "Change colour" on a highlighted block used to call `createHighlight`: a
/// second row and a second create, while the block kept painting `.first`, the
/// original colour. Now the block's painted highlight is recoloured in place:
/// - create never sent: the pending create carries the new colour;
/// - create on the wire: one `PATCH` is sequenced behind it once the server's
///   id arrives (SyncEngine compares the colour it SENT with the row's);
/// - create confirmed: one `PATCH` keyed by the server id.
/// The server ends with the chosen colour, and no second create is journaled.
///
/// Wire shapes: `POST /book/me/notebook` answers `{ entry: { id: "highlight:<uuid>" } }`
/// and `PATCH` takes the deployed `{ highlightId, color, snippet, anchor }`
/// (`~/cf-wt/backend-ref` `app/app/api/book/me/notebook/route.ts:220-236`).
@Suite("Annotation recolour", .serialized)
@MainActor
struct AnnotationRecolourTests {

    private static let account = "account-a"
    private static let bookId = "atomic-habits"
    private static let chapterId = "habit-loop"
    private static let blockText = "The cue triggers the brain"

    // swiftlint:disable:next line_length
    @Test("Change colour on a highlighted block leaves one highlight row painted in the new colour and journals no second create — before the create is confirmed (the server ends with the new colour: the pending create carries it, or one update is sequenced after the create) and after (one PATCH with the server id)")
    func changeColourRecoloursInPlace() async throws {
        // A. Never sent: the pending create is rewritten.
        do {
            let harness = try Harness()
            await harness.choose(.yellow)
            await harness.choose(.blue)
            try harness.expectOneHighlight(painted: .blue)
            #expect(try harness.journal().map(\.mutationId).allSatisfy { $0.hasPrefix("annotation-create:") })
            await harness.drain()
            let requests = await harness.client.requests
            #expect(requests.map(\.method) == [.post])
            #expect(requests.first?.body["color"] as? String == "blue")
        }

        // B. On the wire: the create goes out yellow; the reader picks blue while
        //    it is in flight; the next drain sends ONE PATCH to blue.
        do {
            let harness = try Harness(holdFirstPost: true)
            await harness.choose(.yellow)
            let drain = Task { await harness.drain() }
            await harness.client.waitUntilHeld()
            await harness.choose(.blue)
            await harness.client.release()
            await drain.value
            await harness.drain()
            try harness.expectOneHighlight(painted: .blue)
            let requests = await harness.client.requests
            #expect(requests.map(\.method) == [.post, .patch])
            #expect(requests.first?.body["color"] as? String == "yellow")
            #expect(requests.last?.body["highlightId"] as? String == "srv-1")
            #expect(requests.last?.body["color"] as? String == "blue")
            #expect(try harness.journal().isEmpty)
        }

        // C. Confirmed: one PATCH with the server id.
        do {
            let harness = try Harness()
            await harness.choose(.yellow)
            await harness.drain()
            await harness.choose(.green)
            try harness.expectOneHighlight(painted: .green)
            await harness.drain()
            let requests = await harness.client.requests
            #expect(requests.map(\.method) == [.post, .patch])
            #expect(requests.last?.body["highlightId"] as? String == "srv-1")
            #expect(requests.last?.body["color"] as? String == "green")
            #expect(requests.last?.idempotencyKey?.hasPrefix("annotation-update:") == true)
        }
    }

    @Test("with two legacy highlights on one block, the most recently changed colour is painted")
    func paintsTheMostRecentlyChangedHighlight() async throws {
        let harness = try Harness()
        // What a pre-fix "Change colour" left behind: two rows, the newer blue.
        let older = harness.legacyHighlight(.yellow, createdAt: Date(timeIntervalSince1970: 1_000))
        let newer = harness.legacyHighlight(.blue, createdAt: Date(timeIntervalSince1970: 2_000))
        harness.container.mainContext.insert(newer)
        harness.container.mainContext.insert(older)
        try harness.container.mainContext.save()
        await harness.model.load()

        #expect(AnnotatedBlockPaint.colour(among: harness.model.activeHighlights(forBlock: 0)) == .blue)
        #expect(harness.model.paintedHighlight(forBlock: 0)?.colorRaw == "blue")

        // Recolouring changes the painted (newest) row, and the block shows it.
        await harness.choose(.pink)
        #expect(AnnotatedBlockPaint.colour(among: harness.model.activeHighlights(forBlock: 0)) == .pink)
        #expect(try harness.highlights().filter { $0.colorRaw == "pink" }.count == 1)
        #expect(try harness.highlights().count == 2)

        // A recolour of the OLDER row (from the list) moves it to the front of the paint order.
        harness.model.recolourHighlight(try #require(harness.model.annotations.first { $0.colorRaw == "yellow" }), to: .green)
        await harness.model.settleHighlightWork()
        #expect(AnnotatedBlockPaint.colour(among: harness.model.activeHighlights(forBlock: 0)) == .green)
    }

    @Test("Remove highlight after the create is confirmed removes the one row only after its commit and sends one DELETE with the server id")
    func removeAfterConfirmationReachesTheServer() async throws {
        let harness = try Harness()
        await harness.choose(.yellow)
        await harness.drain()   // confirmed by another context: the reader's copy predates it
        harness.model.removeHighlights(onBlock: 0)
        await harness.model.settleHighlightWork()
        #expect(harness.model.activeHighlights(forBlock: 0).isEmpty)
        await harness.drain()
        let requests = await harness.client.requests
        #expect(requests.map(\.method) == [.post, .delete])
        #expect(requests.last?.query == ["id": "srv-1"])
        #expect(try harness.highlights().isEmpty)
        #expect(try harness.journal().isEmpty)
    }

    @Test("the block menu recolours through the model's colour choice, never a raw create")
    func blockMenuUsesTheRecolourPath() throws {
        let source = try String(contentsOf: Self.sourceURL("Views/Annotation/AnnotatedBlock.swift"), encoding: .utf8)
        #expect(source.contains("annotationModel.chooseHighlightColour("))
        #expect(!source.contains("annotationModel.createHighlight("))
        #expect(source.contains("AnnotatedBlockPaint.colour("))
        #expect(!source.contains(".first?.swiftUIColor"))
    }

    // MARK: - Harness

    private static func sourceURL(_ relative: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // ReaderFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // ReaderFeature
            .appendingPathComponent("Sources/ReaderFeature")
            .appendingPathComponent(relative)
    }

    @MainActor
    private final class Harness {
        let container: ModelContainer
        let client: NotebookWire
        let engine: SyncEngine
        let model: AnnotationModel

        init(holdFirstPost: Bool = false) throws {
            let schema = Schema(PersistenceSchemaV8.models)
            container = try ModelStoreOpener.open(
                for: schema,
                configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            )
            container.mainContext.insert(CachedChapter(
                rowId: CachedChapter.makeRowId(userId: AnnotationRecolourTests.account, bookId: AnnotationRecolourTests.bookId, number: 3),
                userId: AnnotationRecolourTests.account,
                bookId: AnnotationRecolourTests.bookId,
                number: 3,
                dataJSON: #"{"chapterId":"habit-loop","number":3,"title":"The Habit Loop","readingTimeMinutes":6}"#
            ))
            try container.mainContext.save()
            client = NotebookWire(holdFirstPost: holdFirstPost)
            engine = SyncEngine(apiClient: client, container: container)
            model = AnnotationModel(
                bookId: AnnotationRecolourTests.bookId,
                chapterId: AnnotationRecolourTests.chapterId,
                variantKey: "medium",
                toneKey: "direct",
                repository: LiveAnnotationRepository(
                    container: container, accountID: AnnotationRecolourTests.account, triggerSync: {}
                )
            )
        }

        func choose(_ color: HighlightColor) async {
            model.chooseHighlightColour(
                color, blockIndex: 0, blockText: AnnotationRecolourTests.blockText, blockType: "paragraph"
            )
            await model.settleHighlightWork()
        }

        func drain() async {
            await engine.drainPendingWork(userId: AnnotationRecolourTests.account)
        }

        func highlights() throws -> [LocalAnnotation] {
            try ModelContext(container).fetch(FetchDescriptor<LocalAnnotation>())
                .filter { $0.type == "highlight" }
        }

        func journal() throws -> [PendingMutation] {
            try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
        }

        func expectOneHighlight(painted color: HighlightColor) throws {
            let stored = try highlights()
            #expect(stored.count == 1)
            #expect(stored.first?.colorRaw == color.rawValue)
            #expect(model.activeHighlights(forBlock: 0).count == 1)
            #expect(AnnotatedBlockPaint.colour(among: model.activeHighlights(forBlock: 0)) == color)
            #expect(try journal().filter { $0.mutationId.hasPrefix("annotation-create:") }.count <= 1)
        }

        func legacyHighlight(_ color: HighlightColor, createdAt: Date) -> LocalAnnotation {
            let anchor = AnnotationAnchor(
                variantKey: "medium", toneKey: "direct", blockIndex: 0, blockType: "paragraph",
                startChar: 0, endChar: AnnotationRecolourTests.blockText.count,
                snippet: AnnotationRecolourTests.blockText
            )
            return LocalAnnotation(
                bookId: AnnotationRecolourTests.bookId,
                chapterId: AnnotationRecolourTests.chapterId,
                type: "highlight",
                anchorJSON: anchor.asJSON(),
                colorRaw: color.rawValue,
                snippet: anchor.snippet,
                createdAt: createdAt,
                syncState: LocalAnnotationSyncState.synced.rawValue,
                serverEntryId: "legacy-\(color.rawValue)"
            )
        }
    }
}

/// The notebook route as the deployed backend answers it: a create returns
/// `highlight:srv-<n>`, a PATCH echoes the entry. Optionally holds the first
/// POST on the wire until the test releases it.
private actor NotebookWire: APIClientProtocol {
    struct Request: @unchecked Sendable {
        let method: HTTPMethod
        let idempotencyKey: String?
        let body: [String: Any]
        let query: [String: String]
    }

    private(set) var requests: [Request] = []
    private var holdFirstPost: Bool
    private var heldWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var isHeld = false
    private var creates = 0

    init(holdFirstPost: Bool) {
        self.holdFirstPost = holdFirstPost
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let body = (try? JSONSerialization.jsonObject(with: endpoint.httpBody ?? Data())) as? [String: Any] ?? [:]
        let query = Dictionary(endpoint.query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        requests.append(Request(
            method: endpoint.method, idempotencyKey: endpoint.idempotencyKey, body: body, query: query
        ))
        let json: String
        switch endpoint.method {
        case .post:
            creates += 1
            json = #"{"entry":{"id":"highlight:srv-\#(creates)","type":"highlight"}}"#
            if holdFirstPost {
                holdFirstPost = false
                isHeld = true
                heldWaiter?.resume()
                heldWaiter = nil
                await withCheckedContinuation { releaseWaiter = $0 }
            }
        case .patch:
            json = #"{"entry":{"id":"highlight:\#(body["highlightId"] as? String ?? "")","type":"highlight"}}"#
        default:
            json = #"{"deleted":true}"#
        }
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    func waitUntilHeld() async {
        guard !isHeld else { return }
        await withCheckedContinuation { heldWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
