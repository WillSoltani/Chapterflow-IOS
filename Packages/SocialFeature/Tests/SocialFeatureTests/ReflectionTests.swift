import Testing
import Foundation
import Models
import CoreKit
import Networking
@testable import SocialFeature

// MARK: - ChapterReflection model tests

@Suite("ChapterReflection")
struct ChapterReflectionTests {

    @Test("decodes from canonical JSON")
    func decodesFromJSON() throws {
        let json = """
        {
          "reflectionId": "r-abc",
          "bookId": "atomic-habits",
          "chapterN": 3,
          "text": "The habit loop concept really landed for me.",
          "createdAt": "2024-06-01T10:00:00Z"
        }
        """.data(using: .utf8)!

        let reflection = try JSONDecoder.chapterFlow.decode(ChapterReflection.self, from: json)
        #expect(reflection.reflectionId == "r-abc")
        #expect(reflection.bookId == "atomic-habits")
        #expect(reflection.chapterN == 3)
        #expect(reflection.text == "The habit loop concept really landed for me.")
        #expect(reflection.feedbackText == nil)
    }

    @Test("decodes feedbackText when present")
    func decodesFeedbackText() throws {
        let json = """
        {
          "reflectionId": "r-xyz",
          "bookId": "deep-work",
          "chapterN": 1,
          "text": "Deep focus is rare.",
          "createdAt": "2024-06-01T10:00:00Z",
          "feedbackText": "Excellent insight — scarcity creates value."
        }
        """.data(using: .utf8)!

        let reflection = try JSONDecoder.chapterFlow.decode(ChapterReflection.self, from: json)
        #expect(reflection.feedbackText == "Excellent insight — scarcity creates value.")
    }

    @Test("ReflectionsResponse decodes array lossily")
    func reflectionsResponseLossyArray() throws {
        let json = """
        {
          "reflections": [
            {
              "reflectionId": "r1",
              "bookId": "bk",
              "chapterN": 1,
              "text": "Valid",
              "createdAt": "2024-01-01T00:00:00Z"
            },
            null,
            {
              "reflectionId": "r2",
              "bookId": "bk",
              "chapterN": 1,
              "text": "Also valid",
              "createdAt": "2024-01-02T00:00:00Z"
            }
          ]
        }
        """.data(using: .utf8)!

        let response = try JSONDecoder.chapterFlow.decode(ReflectionsResponse.self, from: json)
        #expect(response.reflections.count == 2)
        #expect(response.reflections[0].reflectionId == "r1")
        #expect(response.reflections[1].reflectionId == "r2")
    }

    @Test("ReflectionFeedbackResponse decodes feedbackText")
    func feedbackResponseDecodes() throws {
        let json = """
        { "feedbackText": "Great reflection on the core idea!" }
        """.data(using: .utf8)!

        let response = try JSONDecoder.chapterFlow.decode(ReflectionFeedbackResponse.self, from: json)
        #expect(response.feedbackText == "Great reflection on the core idea!")
    }

    /// Target C. The fixture is copied verbatim from the W1-BE-NOTEBOOK brief
    /// (Contracts, `GET /book/me/reflections/{bookId}/{chapterNumber}`): the
    /// shape `_lib/reflection-core.ts` `reflectionItemToChapterReflection`
    /// serializes for the GET at `route.ts:46-61` (backend base e2326db).
    @Test("the W1 GET decodes with exampleId and updatedAt, ignores unknown keys, one item per example")
    func reflectionsGetDecodesW1FixtureKeyedByExampleId() async throws {
        let w1 = """
        { "reflections": [ {
          "reflectionId": "atomic-habits:3:ex-cue-2", "bookId": "atomic-habits", "chapterN": 3,
          "exampleId": "ex-cue-2", "text": "I stack the cue onto brushing my teeth.",
          "createdAt": "2026-10-01T12:00:00.000Z", "updatedAt": "2026-10-02T08:00:00.000Z",
          "feedbackText": null } ] }
        """
        let decoded = try JSONDecoder.chapterFlow.decode(ReflectionsResponse.self, from: Data(w1.utf8)).reflections
        let item = try #require(decoded.first)
        #expect(decoded.count == 1)
        #expect(item.reflectionId == "atomic-habits:3:ex-cue-2")
        #expect(item.bookId == "atomic-habits")
        #expect(item.chapterN == 3)
        #expect(item.exampleId == "ex-cue-2")
        #expect(item.text == "I stack the cue onto brushing my teeth.")
        #expect(item.createdAt == (try Date("2026-10-01T12:00:00Z", strategy: .iso8601)))
        #expect(item.updatedAt == (try Date("2026-10-02T08:00:00Z", strategy: .iso8601)))
        #expect(item.feedbackText == nil)

        let withUnknownKeys = w1.replacingOccurrences(
            of: #""feedbackText": null"#,
            with: #""feedbackText": null, "mood": "calm", "wordCount": 7"#
        )
        #expect(try JSONDecoder.chapterFlow.decode(
            ReflectionsResponse.self, from: Data(withUnknownKeys.utf8)
        ).reflections == decoded)

        // One reflection per example: the latest-written text, where the example first appears.
        let reSaved = """
        { "reflections": [
          { "reflectionId": "atomic-habits:3:ex-cue-2", "bookId": "atomic-habits", "chapterN": 3,
            "exampleId": "ex-cue-2", "text": "I stack the cue onto brushing my teeth.",
            "createdAt": "2026-10-01T12:00:00.000Z", "updatedAt": "2026-10-01T12:00:00.000Z", "feedbackText": null },
          { "reflectionId": "atomic-habits:3:ex-loop-1", "bookId": "atomic-habits", "chapterN": 3,
            "exampleId": "ex-loop-1", "text": "Craving is the engine of the loop for me.",
            "createdAt": "2026-10-01T13:00:00.000Z", "updatedAt": "2026-10-01T13:00:00.000Z", "feedbackText": null },
          { "reflectionId": "atomic-habits:3:ex-cue-2", "bookId": "atomic-habits", "chapterN": 3,
            "exampleId": "ex-cue-2", "text": "I stack the cue onto my morning coffee instead.",
            "createdAt": "2026-10-01T12:00:00.000Z", "updatedAt": "2026-10-02T08:00:00.000Z", "feedbackText": null }
        ] }
        """
        let listed = try JSONDecoder.chapterFlow.decode(ReflectionsResponse.self, from: Data(reSaved.utf8)).reflections
        #expect(listed.map(\.exampleId) == ["ex-cue-2", "ex-loop-1"])
        #expect(listed.first?.text == "I stack the cue onto my morning coffee instead.")

        // A re-save of the same example replaces its entry instead of adding one.
        let repo = FakeSocialRepository()
        _ = try await repo.postReflection(
            bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2",
            text: "I stack the cue onto brushing my teeth."
        )
        _ = try await repo.postReflection(
            bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2",
            text: "I stack the cue onto my morning coffee instead."
        )
        let fetched = try await repo.getReflections(bookId: "atomic-habits", chapterN: 3)
        #expect(fetched.map(\.exampleId) == ["ex-cue-2"])
        #expect(fetched.map(\.text) == ["I stack the cue onto my morning coffee instead."])
    }
}

// MARK: - PendingReflectionItem tests

@Suite("PendingReflectionItem")
struct PendingReflectionItemTests {

    @Test("defaults to syncState pending")
    func defaultsSyncStatePending() {
        let item = PendingReflectionItem(bookId: "bk", chapterN: 1, text: "Hello")
        #expect(item.syncState == .pending)
        #expect(item.serverReflectionId == nil)
        #expect(item.feedbackState == .none)
        #expect(item.feedbackText == nil)
    }

    @Test("round-trips through JSON encoding")
    func jsonRoundTrip() throws {
        let original = PendingReflectionItem(
            localId: "local-42",
            bookId: "deep-work",
            chapterN: 5,
            text: "Focus is everything.",
            syncState: .synced,
            serverReflectionId: "server-99",
            feedbackState: .received,
            feedbackText: "Well observed!"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PendingReflectionItem.self, from: data)

        #expect(decoded.localId == "local-42")
        #expect(decoded.bookId == "deep-work")
        #expect(decoded.chapterN == 5)
        #expect(decoded.syncState == .synced)
        #expect(decoded.serverReflectionId == "server-99")
        #expect(decoded.feedbackState == .received)
        #expect(decoded.feedbackText == "Well observed!")
    }
}

// MARK: - FakeSocialRepository reflection tests

@Suite("FakeSocialRepository — reflections")
struct FakeSocialRepositoryReflectionTests {

    @Test("getReflections returns empty list for unset book/chapter")
    func getReflectionsEmpty() async throws {
        let repo = FakeSocialRepository()
        let reflections = try await repo.getReflections(bookId: "bk", chapterN: 1)
        #expect(reflections.isEmpty)
    }

    @Test("getReflections returns seeded reflections")
    func getReflectionsSeeded() async throws {
        let refl = ChapterReflection(
            reflectionId: "r1", bookId: "bk", chapterN: 2,
            text: "Hello world", createdAt: Date()
        )
        let repo = FakeSocialRepository(
            serverReflections: ["bk": ["2": [refl]]]
        )
        let fetched = try await repo.getReflections(bookId: "bk", chapterN: 2)
        #expect(fetched.count == 1)
        #expect(fetched[0].reflectionId == "r1")
    }

    @Test("postReflection saves in fake and appends to server list")
    func postReflectionAutoSyncs() async throws {
        let repo = FakeSocialRepository()
        let outcome = try await repo.postReflection(bookId: "bk", chapterN: 1, exampleId: "ex-1", text: "My thought")
        guard case .saved(let stored, _) = outcome else {
            Issue.record("expected saved, got \(outcome)")
            return
        }
        #expect(stored.exampleId == "ex-1")
        #expect(!stored.reflectionId.isEmpty)

        let serverList = try? await repo.getReflections(bookId: "bk", chapterN: 1)
        #expect(serverList?.count == 1)
        #expect(serverList?.first?.text == "My thought")
    }

    @Test("getPendingReflections returns only items for matching book/chapter")
    func getPendingFiltersCorrectly() async throws {
        let repo = FakeSocialRepository(error: .offline)
        _ = try await repo.postReflection(bookId: "bk", chapterN: 1, exampleId: "ex-1", text: "Chapter 1 thought")
        _ = try await repo.postReflection(bookId: "bk", chapterN: 2, exampleId: "ex-1", text: "Chapter 2 thought")

        let ch1Pending = await repo.getPendingReflections(bookId: "bk", chapterN: 1)
        let ch2Pending = await repo.getPendingReflections(bookId: "bk", chapterN: 2)
        #expect(ch1Pending.count == 1)
        #expect(ch2Pending.count == 1)
        #expect(ch1Pending[0].text == "Chapter 1 thought")
        #expect(ch2Pending[0].text == "Chapter 2 thought")
    }

    @Test("requestFeedback returns AI feedback text")
    func requestFeedbackReturnsText() async throws {
        let repo = FakeSocialRepository()
        let text = try await repo.requestFeedback(
            bookId: "bk", chapterN: 1, exampleId: "ex-1", reflectionText: "My reflection on the chapter"
        )
        #expect(!text.isEmpty)
    }

    @Test("requestFeedback propagates forced error")
    func requestFeedbackForcedError() async {
        let repo = FakeSocialRepository(error: .offline)
        var caught = false
        do {
            _ = try await repo.requestFeedback(
                bookId: "bk", chapterN: 1, exampleId: "ex-1", reflectionText: "My reflection on the chapter"
            )
        } catch let e as AppError {
            if case .offline = e { caught = true }
        } catch {}
        #expect(caught)
    }

    @Test("queueFeedbackForPending marks item feedbackState as pending")
    func queueFeedbackMarksPending() async throws {
        let repo = FakeSocialRepository(error: .offline)
        let outcome = try await repo.postReflection(bookId: "bk", chapterN: 1, exampleId: "ex-1", text: "Insight")
        guard case .pending(let posted) = outcome else {
            Issue.record("expected pending, got \(outcome)")
            return
        }
        let updated = try await repo.queueFeedbackForPending(localId: posted.localId)
        #expect(updated?.feedbackState == .pending)
    }

    @Test("syncPendingReflections returns current pending list")
    func syncPendingReflectionsReturns() async throws {
        let repo = FakeSocialRepository(error: .offline)
        _ = try await repo.postReflection(bookId: "bk", chapterN: 3, exampleId: "ex-1", text: "To sync")
        let result = try await repo.syncPendingReflections(bookId: "bk", chapterN: 3)
        #expect(!result.isEmpty)
    }
}

// MARK: - ReflectionOutbox tests

@Suite("ReflectionOutbox")
struct ReflectionOutboxTests {

    private let accountA = "account-v1-" + String(repeating: "a", count: 64)
    private let accountB = "account-v1-" + String(repeating: "b", count: 64)

    // Each test gets its own temp file so tests are hermetic and don't touch real app storage.
    private func makeOutbox() -> (outbox: ReflectionOutbox, permit: SessionWorkPermit) {
        let tmpFile = FileManager.default.temporaryDirectory
            .appending(path: "test_outbox_\(UUID().uuidString).json")
        let permit = SessionWorkPermit()
        return (ReflectionOutbox(fileURL: tmpFile, workPermit: permit), permit)
    }

    @Test("append and query by bookId/chapterN")
    func appendAndQuery() async throws {
        let (outbox, permit) = makeOutbox()
        let ticket = try permit.begin()
        let id = UUID().uuidString
        let item = PendingReflectionItem(localId: id, bookId: "bk", chapterN: 4, text: "Test")
        try await outbox.append(item, ticket: ticket)

        let fetched = await outbox.all(bookId: "bk", chapterN: 4)
        let match = fetched.first { $0.localId == id }
        #expect(match != nil)
        #expect(match?.text == "Test")
    }

    @Test("update replaces item with matching localId")
    func updateReplacesItem() async throws {
        let (outbox, permit) = makeOutbox()
        let ticket = try permit.begin()
        var item = PendingReflectionItem(localId: "u-1", bookId: "bk", chapterN: 4, text: "Initial")
        try await outbox.append(item, ticket: ticket)

        item.syncState = .synced
        item.serverReflectionId = "server-1"
        try await outbox.update(item, ticket: ticket)

        let fetched = await outbox.all(bookId: "bk", chapterN: 4)
        let match = fetched.first { $0.localId == "u-1" }
        #expect(match?.syncState == .synced)
        #expect(match?.serverReflectionId == "server-1")
    }

    @Test("markFeedbackPending sets feedbackState")
    func markFeedbackPendingSetsState() async throws {
        let (outbox, permit) = makeOutbox()
        let ticket = try permit.begin()
        let item = PendingReflectionItem(localId: "fb-1", bookId: "bk", chapterN: 4, text: "Hi")
        try await outbox.append(item, ticket: ticket)
        try await outbox.markFeedbackPending(localId: "fb-1", ticket: ticket)

        let fetched = await outbox.all(bookId: "bk", chapterN: 4)
        let match = fetched.first { $0.localId == "fb-1" }
        #expect(match?.feedbackState == .pending)
    }

    @Test("markFeedbackReceived stores feedback text")
    func markFeedbackReceivedStoresText() async throws {
        let (outbox, permit) = makeOutbox()
        let ticket = try permit.begin()
        let item = PendingReflectionItem(localId: "fb-2", bookId: "bk", chapterN: 4, text: "Hi")
        try await outbox.append(item, ticket: ticket)
        try await outbox.markFeedbackReceived(
            localId: "fb-2",
            feedbackText: "Great work!",
            ticket: ticket
        )

        let fetched = await outbox.all(bookId: "bk", chapterN: 4)
        let match = fetched.first { $0.localId == "fb-2" }
        #expect(match?.feedbackState == .received)
        #expect(match?.feedbackText == "Great work!")
    }

    @Test("remove deletes item with matching localId")
    func removeDeletesItem() async throws {
        let (outbox, permit) = makeOutbox()
        let ticket = try permit.begin()
        let item = PendingReflectionItem(localId: "del-1", bookId: "bk", chapterN: 4, text: "Gone")
        try await outbox.append(item, ticket: ticket)
        try await outbox.remove(localId: "del-1", ticket: ticket)

        let fetched = await outbox.all(bookId: "bk", chapterN: 4)
        #expect(fetched.allSatisfy { $0.localId != "del-1" })
    }

    @Test("all filters by bookId and chapterN")
    func allFiltersByBookAndChapter() async throws {
        let (outbox, permit) = makeOutbox()
        let ticket = try permit.begin()
        try await outbox.append(
            PendingReflectionItem(localId: "a1", bookId: "bk1", chapterN: 1, text: "A"),
            ticket: ticket
        )
        try await outbox.append(
            PendingReflectionItem(localId: "a2", bookId: "bk1", chapterN: 2, text: "B"),
            ticket: ticket
        )
        try await outbox.append(
            PendingReflectionItem(localId: "a3", bookId: "bk2", chapterN: 1, text: "C"),
            ticket: ticket
        )

        let ch1 = await outbox.all(bookId: "bk1", chapterN: 1)
        let ch2 = await outbox.all(bookId: "bk1", chapterN: 2)
        let bk2 = await outbox.all(bookId: "bk2", chapterN: 1)

        #expect(ch1.contains { $0.localId == "a1" })
        #expect(!ch1.contains { $0.localId == "a2" })
        #expect(ch2.contains { $0.localId == "a2" })
        #expect(bk2.contains { $0.localId == "a3" })
    }

    @Test("account B cannot read or drain account A pending reflections")
    func accountOutboxesAreIsolated() async throws {
        let applicationSupport = FileManager.default.temporaryDirectory
            .appending(path: "ReflectionAccountIsolation-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: applicationSupport) }
        let permitA = SessionWorkPermit()
        let outboxA = try ReflectionOutbox(
            storageNamespace: accountA,
            applicationSupportDirectory: applicationSupport,
            workPermit: permitA
        )
        let outboxB = try ReflectionOutbox(
            storageNamespace: accountB,
            applicationSupportDirectory: applicationSupport
        )
        let pending = PendingReflectionItem(
            localId: "owned-by-a",
            bookId: "book-a",
            chapterN: 1,
            text: "Synthetic account A reflection",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try await outboxA.append(pending, ticket: permitA.begin())

        #expect(await outboxB.all(bookId: "book-a", chapterN: 1).isEmpty)
        let relaunchedA = try ReflectionOutbox(
            storageNamespace: accountA,
            applicationSupportDirectory: applicationSupport
        )
        #expect(await relaunchedA.all(bookId: "book-a", chapterN: 1) == [pending])
    }

    @Test("legacy unknown-owner outbox remains untouched and unattributed")
    func legacyOutboxIsPreserved() async throws {
        let applicationSupport = FileManager.default.temporaryDirectory
            .appending(path: "ReflectionLegacyPreservation-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: applicationSupport) }
        let legacyDirectory = applicationSupport
            .appending(path: "ChapterFlow", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
        let legacyURL = legacyDirectory.appending(path: "pending_reflections.json")
        let legacyData = Data("legacy-unknown-owner".utf8)
        try legacyData.write(to: legacyURL)

        let outboxA = try ReflectionOutbox(
            storageNamespace: accountA,
            applicationSupportDirectory: applicationSupport
        )
        let outboxB = try ReflectionOutbox(
            storageNamespace: accountB,
            applicationSupportDirectory: applicationSupport
        )

        #expect(await outboxA.all(bookId: "book", chapterN: 1).isEmpty)
        #expect(await outboxB.all(bookId: "book", chapterN: 1).isEmpty)
        #expect(try Data(contentsOf: legacyURL) == legacyData)
    }

    @Test("invalid namespace fails with a value-free error and creates no path")
    func invalidNamespaceFailsClosedAndRedacted() {
        let applicationSupport = FileManager.default.temporaryDirectory
            .appending(path: "ReflectionInvalidNamespace-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: applicationSupport) }
        let rawValue = "../private-account@example.test"

        #expect(throws: SocialPrivateStorageFailure.invalidStorageNamespace) {
            _ = try ReflectionOutbox(
                storageNamespace: rawValue,
                applicationSupportDirectory: applicationSupport
            )
        }
        #expect(!FileManager.default.fileExists(atPath: applicationSupport.path))
        let error = SocialPrivateStorageFailure.invalidStorageNamespace
        #expect(!String(describing: error).contains(rawValue))
        #expect(Mirror(reflecting: error).children.isEmpty)
    }

    @Test("corrupt account outbox fails closed instead of appearing empty")
    func corruptScopedOutboxFailsClosed() throws {
        let applicationSupport = FileManager.default.temporaryDirectory
            .appending(path: "ReflectionCorruptOutbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: applicationSupport) }
        let accountDirectory = applicationSupport
            .appending(path: "com.chapterflow", directoryHint: .isDirectory)
            .appending(path: "accounts", directoryHint: .isDirectory)
            .appending(path: accountA, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: accountDirectory, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(
            to: accountDirectory.appending(path: "pending_reflections.json")
        )

        #expect(throws: SocialPrivateStorageFailure.unreadableReflectionOutbox) {
            _ = try ReflectionOutbox(
                storageNamespace: accountA,
                applicationSupportDirectory: applicationSupport
            )
        }
    }
}

// MARK: - ReflectionRow tests

/// What one listed reflection may claim (CL-114, invariants 4, 6 and 7).
/// `ReflectionRow` replaced `ReflectionDisplayItem` in stage 4: the old type
/// showed a local item's queued feedback text and exposed the feedback
/// request ids that invariant 20 removes from the UI.
@Suite("ReflectionRow")
struct ReflectionRowTests {

    @Test("a history item reads saved and carries its cached feedback")
    func serverItemIsSavedWithItsFeedback() {
        let refl = ChapterReflection(
            reflectionId: "atomic-habits:3:ex-1", bookId: "bk", chapterN: 3,
            text: "Text", createdAt: Date(), feedbackText: "Excellent!", exampleId: "ex-1"
        )
        let row = ReflectionRow(server: refl)
        #expect(row.status == .saved)
        #expect(row.exampleId == "ex-1")
        #expect(row.feedbackText == "Excellent!")
        #expect(ReflectionRow(server: .preview(feedbackText: nil)).feedbackText == nil)
    }

    @Test("a local item never shows feedback, even one the base outbox received")
    func localItemNeverShowsFeedback() {
        var item = PendingReflectionItem(bookId: "bk", chapterN: 1, exampleId: "ex-1", text: "Hi")
        item.feedbackState = .received
        item.feedbackText = "Good job!"
        #expect(ReflectionRow(local: item).feedbackText == nil)
    }

    @Test("each local state reads only what it established")
    func localStatesReadHonestly() {
        func status(_ state: PendingReflectionItem.SyncState, exampleId: String? = "ex-1",
                    rejection: ReflectionSaveRejection? = nil) -> ReflectionRowStatus {
            ReflectionRow(local: PendingReflectionItem(
                bookId: "bk", chapterN: 1, exampleId: exampleId, text: "Hi",
                syncState: state, rejection: rejection
            )).status
        }
        #expect(status(.pending) == .notSavedYet)
        #expect(status(.sent) == .sentUnconfirmed)
        #expect(status(.synced) == .sentUnconfirmed, "a base-format synced item was never confirmed by a history read")
        let locked = ReflectionSaveRejection(code: "chapter_locked", message: "This chapter is locked.")
        #expect(status(.rejected, rejection: locked) == .notSaved(reason: "This chapter is locked."))
        #expect(status(.pending, exampleId: nil) == .notSaved(reason: ReflectionsCopy.notLinked))
        #expect(ReflectionRowView.statusTitle(.saved) == "Saved")
        #expect(ReflectionRowView.statusTitle(.sentUnconfirmed) == "Sent, not yet confirmed")
        #expect(ReflectionRowView.statusTitle(.notSavedYet) == "Not saved yet")
        #expect(ReflectionRowView.statusTitle(.notSaved(reason: "x")) == "Not saved")
    }
}
