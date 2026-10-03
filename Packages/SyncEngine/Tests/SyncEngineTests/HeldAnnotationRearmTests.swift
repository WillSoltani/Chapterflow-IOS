import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// W3-NOTEBOOK (CL-001, Invariant 3) — reader annotations the base build held
/// because they carried no chapter number are released once their chapter is
/// known from the account's own cache, exactly once and under the same mutation id.
///
/// Every base build journaled highlight/note/bookmark creates with only the
/// opaque string `chapterId`, and dispatch quarantined them as
/// `sync.quarantine.unrepresentable_on_deployed_contract`. The number is never
/// parsed out of the `chapterId` string: it comes from the account's
/// `CachedChapter` row (whose `dataJSON` names the chapterId) or, failing that,
/// the `CachedManifest` chapter list. Unresolvable rows stay held and counted.
@Suite("Held annotation re-arm", .serialized)
struct HeldAnnotationRearmTests {

    private typealias Fix = FirstClassNotebookFixtures
    private static let unrepresentable = "sync.quarantine.unrepresentable_on_deployed_contract"

    // swiftlint:disable:next line_length
    @Test("a base-shaped quarantined highlight create whose chapter resolves is re-armed once with that chapterNumber, keeps its mutationId, and is sent once; an unresolvable one stays quarantined and counted")
    @MainActor
    func resolvableHeldRowsAreRearmedOnce() async throws {
        let context = try resetRearmStore()
        insertHeldHighlight("held-chapter", chapterId: "ch-habit-loop", in: context)
        insertHeldHighlight("held-manifest", chapterId: "ch-from-manifest", in: context)
        insertHeldHighlight("held-unresolved", chapterId: "ch-not-cached", in: context)
        context.insert(Fix.readerAnnotation("held-note", type: "note"))
        context.insert(Fix.row(
            "annotation-create:held-note", kind: .notebookWrite,
            payload: Fix.readerNoteCreatePayload(localAnnotationId: "held-note", chapterNumber: nil),
            status: .quarantined, lastError: Self.unrepresentable
        ))
        context.insert(cachedChapter(userId: Fix.account, number: 3, chapterId: "ch-habit-loop"))
        context.insert(cachedManifest(userId: Fix.account, chapters: [("ch-from-manifest", 5)]))
        // Another account caching the unresolved chapter must not resolve it here.
        context.insert(cachedChapter(userId: "account-b", number: 9, chapterId: "ch-not-cached"))
        try context.save()
        let client = FirstClassNotebookClient { endpoint in
            let body = (try? JSONSerialization.jsonObject(with: endpoint.httpBody ?? Data())) as? [String: Any]
            return body?["type"] as? String == "note"
                ? .success(Fix.noteCreateResponse)
                : .success(#"{"entry":{"id":"highlight:srv-\#(body?["chapterNumber"] as? Int ?? -1)"}}"#)
        }
        let engine = SyncEngine(apiClient: client, container: rearmContainer)

        await engine.drainAndWait(userId: Fix.account)
        await engine.drainAndWait(userId: Fix.account)

        let endpoints = await client.endpoints
        #expect(endpoints.count == 3)   // each resolvable row exactly once, across two drains
        let byKey = Dictionary(uniqueKeysWithValues: try endpoints.map {
            (try #require($0.idempotencyKey), try firstClassBodyObject($0))
        })
        // Same mutation id on the wire, so the server's idempotency replay dedupes.
        #expect(Set(byKey.keys) == [
            "annotation-create:held-chapter", "annotation-create:held-manifest", "annotation-create:held-note",
        ])
        #expect(byKey["annotation-create:held-chapter"]?["chapterNumber"] as? Int == 3)
        #expect(byKey["annotation-create:held-manifest"]?["chapterNumber"] as? Int == 5)
        #expect(byKey["annotation-create:held-note"]?["chapterNumber"] as? Int == 3)
        #expect(byKey["annotation-create:held-note"]?["type"] as? String == "note")

        let verification = ModelContext(rearmContainer)
        #expect(fetchRearmMutation("annotation-create:held-chapter", from: verification) == nil)
        #expect(fetchRearmAnnotation("held-chapter", from: verification)?.serverEntryId == "srv-3")
        let unresolved = try #require(fetchRearmMutation("annotation-create:held-unresolved", from: verification))
        #expect(unresolved.status == .quarantined)
        #expect(unresolved.lastError == Self.unrepresentable)
        #expect(!unresolved.payloadJSON.contains("chapterNumber"))
        #expect(await engine.quarantinedMutationCount(userId: Fix.account) == 1)
    }

    @Test("a chapter cached after launch releases its held row on the next drain, and the row keeps its id and attempts")
    @MainActor
    func chapterCachedLaterIsPickedUpOnTheNextDrain() async throws {
        let context = try resetRearmStore()
        insertHeldHighlight("held-later", chapterId: "ch-habit-loop", attemptCount: 2, in: context)
        try context.save()
        let client = FirstClassNotebookClient { _ in .failure(.offline) }
        let engine = SyncEngine(apiClient: client, container: rearmContainer)

        await engine.drainAndWait(userId: Fix.account)
        #expect(await client.callCount == 0)   // nothing to resolve yet: held, not guessed

        context.insert(cachedChapter(userId: Fix.account, number: 3, chapterId: "ch-habit-loop"))
        try context.save()
        await engine.drainAndWait(userId: Fix.account)

        #expect(await client.callCount > 0)
        let verification = ModelContext(rearmContainer)
        let row = try #require(fetchRearmMutation("annotation-create:held-later", from: verification))
        // Re-armed into the retryable set (offline is transient), not deleted.
        #expect(row.status == .failed)
        #expect(row.attemptCount == 3)
        #expect(row.payloadJSON.contains(#""chapterNumber":3"#))
        #expect(await client.endpoints.allSatisfy { $0.idempotencyKey == "annotation-create:held-later" })
    }

    @Test("a held row the server later refuses is never re-armed a second time")
    @MainActor
    func rearmHappensExactlyOnce() async throws {
        let context = try resetRearmStore()
        insertHeldHighlight("held-once", chapterId: "ch-habit-loop", in: context)
        context.insert(cachedChapter(userId: Fix.account, number: 3, chapterId: "ch-habit-loop"))
        try context.save()
        let client = FirstClassNotebookClient { _ in .failure(.invalidInput("invalid_input")) }
        let engine = SyncEngine(apiClient: client, container: rearmContainer)

        for _ in 0..<12 { await engine.drainAndWait(userId: Fix.account) }

        // Sent once per drain until the terminal ceiling, then held for good:
        // re-arming never resets the policy that a refusal is counted against.
        let verification = ModelContext(rearmContainer)
        let row = try #require(fetchRearmMutation("annotation-create:held-once", from: verification))
        #expect(row.status == .quarantined)
        #expect(row.lastError == MutationQuarantineReason.terminalRetryExhausted.safeCode)
        #expect(await client.callCount == 8)
    }
}

// MARK: - Store

// swiftlint:disable:next force_try
private let rearmContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func resetRearmStore() throws -> ModelContext {
    let context = rearmContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.delete(model: LocalAnnotation.self)
    try context.delete(model: CachedKeyValue.self)
    try context.delete(model: CachedChapter.self)
    try context.delete(model: CachedManifest.self)
    try context.save()
    return context
}

/// A highlight create exactly as a base build left it: journaled without a
/// chapter number and quarantined as unrepresentable by the base dispatcher.
@MainActor
private func insertHeldHighlight(
    _ annotationId: String,
    chapterId: String,
    attemptCount: Int = 0,
    in context: ModelContext
) {
    context.insert(LocalAnnotation(
        annotationId: annotationId, bookId: "atomic-habits", chapterId: chapterId,
        type: "highlight", anchorJSON: #"{"variantKey":"standard"}"#, colorRaw: "yellow",
        snippet: "The cue triggers the brain"
    ))
    let row = FirstClassNotebookFixtures.row(
        "annotation-create:\(annotationId)", kind: .highlightWrite,
        payload: FirstClassNotebookFixtures.baseHighlightCreatePayload(
            localAnnotationId: annotationId, chapterId: chapterId
        ),
        status: .quarantined,
        lastError: "sync.quarantine.unrepresentable_on_deployed_contract"
    )
    row.attemptCount = attemptCount
    context.insert(row)
}

/// A `CachedChapter` row as `LiveReaderRepository` writes it: the number is the
/// row's own column, and its `dataJSON` names the chapter id.
private func cachedChapter(userId: String, number: Int, chapterId: String) -> CachedChapter {
    CachedChapter(
        rowId: CachedChapter.makeRowId(userId: userId, bookId: "atomic-habits", number: number),
        userId: userId,
        bookId: "atomic-habits",
        number: number,
        dataJSON: #"{"chapterId":"\#(chapterId)","number":\#(number),"title":"The Habit Loop","readingTimeMinutes":6}"#
    )
}

private func cachedManifest(userId: String, chapters: [(String, Int)]) -> CachedManifest {
    let list = chapters.map {
        #"{"chapterId":"\#($0.0)","number":\#($0.1),"title":"Chapter","readingTimeMinutes":5}"#
    }.joined(separator: ",")
    return CachedManifest(
        rowId: CachedManifest.makeRowId(userId: userId, bookId: "atomic-habits"),
        userId: userId,
        bookId: "atomic-habits",
        dataJSON: #"{"bookId":"atomic-habits","title":"Atomic Habits","chapters":[\#(list)]}"#
    )
}

@MainActor
private func fetchRearmMutation(_ id: String, from context: ModelContext) -> PendingMutation? {
    try? context.fetch(FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.mutationId == id })).first
}

@MainActor
private func fetchRearmAnnotation(_ id: String, from context: ModelContext) -> LocalAnnotation? {
    try? context.fetch(FetchDescriptor<LocalAnnotation>(predicate: #Predicate { $0.annotationId == id })).first
}
