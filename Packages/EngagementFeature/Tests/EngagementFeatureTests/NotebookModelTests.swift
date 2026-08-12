import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit
import Persistence
import SwiftData

// MARK: - NotebookModel Tests

@Suite("NotebookModel — filtering")
@MainActor
struct NotebookModelTests {

    private func makeModel() -> NotebookModel {
        NotebookModel.preview  // Uses preloaded fixture data
    }

    @Test("filteredEntries returns all when no filters set")
    func noFiltersReturnsAll() {
        let model = makeModel()
        #expect(model.filteredEntries.count == NotebookEntry.previewEntries.count)
    }

    @Test("searchText filters by content")
    func searchByContent() {
        let model = makeModel()
        model.searchText = "deep work"
        let results = model.filteredEntries
        #expect(results.allSatisfy {
            $0.content?.lowercased().contains("deep work") == true
            || $0.quote?.lowercased().contains("deep work") == true
            || $0.bookTitle?.lowercased().contains("deep work") == true
        })
    }

    @Test("searchText filters by book title")
    func searchByBookTitle() {
        let model = makeModel()
        model.searchText = "Atomic Habits"
        let results = model.filteredEntries
        #expect(!results.isEmpty)
        #expect(results.allSatisfy { $0.bookTitle == "Atomic Habits" })
    }

    @Test("searchText is case-insensitive")
    func searchCaseInsensitive() {
        let model = makeModel()
        model.searchText = "atomic habits"
        let lowerResults = model.filteredEntries.count
        model.searchText = "ATOMIC HABITS"
        let upperResults = model.filteredEntries.count
        #expect(lowerResults == upperResults)
    }

    @Test("selectedTypeFilter filters by type")
    func typeFilter() {
        let model = makeModel()
        model.selectedTypeFilter = .note
        let results = model.filteredEntries
        #expect(!results.isEmpty)
        #expect(results.allSatisfy { $0.type == .note })
    }

    @Test("selectedTypeFilter = nil returns all types")
    func typeFilterNilReturnsAll() {
        let model = makeModel()
        model.selectedTypeFilter = .note
        model.selectedTypeFilter = nil
        #expect(model.filteredEntries.count == NotebookEntry.previewEntries.count)
    }

    @Test("selectedTags filters by matching tags")
    func tagFilter() {
        let model = makeModel()
        model.selectedTags = ["habits"]
        let results = model.filteredEntries
        #expect(!results.isEmpty)
        #expect(results.allSatisfy { $0.effectiveTags.contains("habits") })
    }

    @Test("selectedTags uses OR logic (any matching tag)")
    func tagFilterOrLogic() {
        let model = makeModel()
        model.selectedTags = ["habits", "focus"]
        let results = model.filteredEntries
        #expect(!results.isEmpty)
        for entry in results {
            let tags = Set(entry.effectiveTags)
            #expect(!tags.isDisjoint(with: ["habits", "focus"]))
        }
    }

    @Test("availableTags contains unique tags from all entries")
    func availableTagsUnique() {
        let model = makeModel()
        let tags = model.availableTags
        // Must be unique
        #expect(Set(tags).count == tags.count)
        // Must be sorted
        #expect(tags == tags.sorted())
    }

    @Test("clearFilters resets all filter state")
    func clearFilters() {
        let model = makeModel()
        model.searchText = "deep work"
        model.selectedTypeFilter = .note
        model.selectedTags = ["habits"]
        model.clearFilters()
        #expect(model.searchText.isEmpty)
        #expect(model.selectedTypeFilter == nil)
        #expect(model.selectedTags.isEmpty)
        #expect(!model.hasActiveFilters)
    }

    @Test("toggleTag adds and removes tags")
    func toggleTag() {
        let model = makeModel()
        model.toggleTag("habits")
        #expect(model.selectedTags.contains("habits"))
        model.toggleTag("habits")
        #expect(!model.selectedTags.contains("habits"))
    }

    @Test("hasActiveFilters detects active search text")
    func hasActiveFiltersSearchText() {
        let model = makeModel()
        #expect(!model.hasActiveFilters)
        model.searchText = "  test  "
        #expect(model.hasActiveFilters)
    }

    @Test("filteredEntries sorted most-recent-first")
    func sortedByDate() {
        let model = makeModel()
        let entries = model.filteredEntries
        let dates = entries.map(\.updatedAt)
        #expect(dates == dates.sorted(by: >))
    }

    @Test("deleteEntry removes the entry when the server accepts the delete")
    func deleteEntryRemovesOnAcceptedDelete() async {
        // `DELETE /book/me/notebook?id=` addresses HIGHLIGHTS, so that is the
        // entry a confirmed delete can actually remove.
        let model = NotebookModel.previewAcceptingWrites
        let initial = model.allEntries.count
        let target = model.allEntries.first { $0.entryId.hasPrefix("highlight:") }!.entryId
        await model.deleteEntry(entryId: target)
        #expect(model.allEntries.count == initial - 1)
        #expect(!model.allEntries.map(\.entryId).contains(target))
    }
}

// MARK: - Honest write state

/// WP-NOTE-02 — the view model must not turn a refused write into a silent one.
///
/// The repository refuses the writes the deployed contract cannot express — a
/// note's text, and a delete aimed at an entry the highlight routes cannot
/// address. Everything below asserts that the refusal reaches the screen: the
/// reader's text stays, the row stays, the entry is marked unsaved, and a
/// designed notice is raised.
@Suite("NotebookModel — honest write state")
@MainActor
struct NotebookModelHonestStateTests {

    @Test("a refused edit is never shown as saved")
    func refusedEditIsNotShownAsSaved() async {
        let model = NotebookModel.preview
        let target = model.allEntries.first { $0.type == .note }!
        let original = target.content

        await model.saveEdit(entryId: target.entryId, content: "what I actually wrote", tags: [])

        // The reader's own words are on screen…
        let shown = model.allEntries.first { $0.entryId == target.entryId }
        #expect(shown?.content == "what I actually wrote")
        #expect(shown?.content != original)
        // …and the app says plainly that they are not saved.
        #expect(model.mutationNotice == .writeNotSupported)
    }

    @Test("a refused delete leaves the row on screen")
    func refusedDeleteKeepsRow() async {
        let model = NotebookModel.preview
        let initial = model.allEntries.count
        let target = model.allEntries[0].entryId

        await model.deleteEntry(entryId: target)

        #expect(model.allEntries.count == initial)
        #expect(model.allEntries.map(\.entryId).contains(target))
        #expect(model.mutationNotice == .writeNotSupported)
    }

    @Test("a write-not-supported notice offers no retry it cannot honour")
    func unsupportedNoticeIsNotRetryable() {
        #expect(NotebookMutationNotice.writeNotSupported.isRetryable == false)
        #expect(NotebookMutationNotice.queuedOffline.isRetryable == false)
        #expect(NotebookMutationNotice.writeFailed.isRetryable)
    }

    @Test("an accepted delete clears the notice and removes the confirmed entry")
    func acceptedDeleteClearsNotice() async {
        // The counterpart of the refusal cases: a write the deployed route CAN
        // apply raises no notice and leaves nothing marked unsaved.
        let model = NotebookModel.previewAcceptingWrites
        let target = model.allEntries.first { $0.entryId.hasPrefix("highlight:") }!.entryId
        await model.deleteEntry(entryId: target)
        #expect(model.mutationNotice == nil)
        #expect(model.unsyncedEntryIds.isEmpty)
        #expect(!model.allEntries.map(\.entryId).contains(target))
    }

    @Test("dismissing the notice does not un-mark the unsaved entries")
    func dismissKeepsUnsyncedMarkers() async {
        let model = NotebookModel.previewUnsynced
        #expect(model.isUnsynced("entry-1"))
        model.dismissMutationNotice()
        #expect(model.mutationNotice == nil)
        #expect(model.isUnsynced("entry-1"))
        #expect(model.blockedMutationCount == 2)
    }
}

// MARK: - Refresh must not erase a populated notebook

/// WP-NOTE-02 — a transient read failure does not erase valid cached content
/// (AGENTS §15; the LIB-DETAIL honest-state doctrine).
///
/// A reader with 40 notes who pulls to refresh into a 500 must still have 40
/// notes. The refresh is allowed to say it failed; it is not allowed to blank
/// the screen while it runs, and it is not allowed to replace the notes with a
/// full-screen "Couldn't Load Notebook".
@Suite("NotebookModel — a failed refresh keeps the notebook")
@MainActor
struct NotebookRefreshRetentionTests {

    private func makeModel(_ client: ScriptedNotebookClient) -> NotebookModel {
        NotebookModel(
            repository: NotebookRepository(
                apiClient: client,
                accountId: "account-a",
                modelContainer: nil
            )
        )
    }

    /// Polls the client rather than sleeping a fixed window, so the assertion
    /// lands mid-request without a timing assumption.
    private func waitForRequestInFlight(_ client: ScriptedNotebookClient) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            if await client.isRequestInFlight() { return }
            if ContinuousClock.now >= deadline { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test("a refresh that fails leaves every entry on screen")
    func failedRefreshKeepsEntries() async {
        let client = ScriptedNotebookClient(entries: NotebookEntry.previewEntries)
        let model = makeModel(client)
        await model.load().value
        #expect(model.allEntries.count == NotebookEntry.previewEntries.count)

        await client.failFetches()
        await model.refresh()

        // The reader's notes are still here…
        #expect(model.allEntries.count == NotebookEntry.previewEntries.count)
        // …the failure is an inline banner, not a takeover of the screen…
        #expect(model.refreshFailure != nil)
        #expect(model.blockingLoadError == nil)
        // …and nothing is redacted into skeletons.
        #expect(model.isInitialLoading == false)
    }

    @Test("a refresh in flight never replaces the notes with skeletons")
    func inFlightRefreshKeepsEntries() async {
        let client = ScriptedNotebookClient(entries: NotebookEntry.previewEntries)
        let model = makeModel(client)
        await model.load().value
        #expect(model.allEntries.isEmpty == false)

        await client.hold()
        let refresh = Task { await model.refresh() }
        await waitForRequestInFlight(client)

        // Mid-request: the notebook still shows the notebook. `loadState` is
        // pinned directly because that is what the bug moved — a refresh used to
        // drop straight to `.loading` and hand the screen six skeleton rows.
        #expect(model.loadState.isLoading == false)
        #expect(model.isInitialLoading == false)
        #expect(model.allEntries.count == NotebookEntry.previewEntries.count)

        await client.release()
        await refresh.value
        #expect(model.allEntries.count == NotebookEntry.previewEntries.count)
    }

    @Test("a recovered refresh clears the banner")
    func recoveredRefreshClearsBanner() async {
        let client = ScriptedNotebookClient(entries: NotebookEntry.previewEntries)
        let model = makeModel(client)
        await model.load().value

        await client.failFetches()
        await model.refresh()
        #expect(model.refreshFailure != nil)

        await client.succeedFetches()
        await model.refresh()
        #expect(model.refreshFailure == nil)
        #expect(model.allEntries.count == NotebookEntry.previewEntries.count)
    }

    @Test("a first load with nothing cached still fails to the whole screen")
    func emptyFirstLoadFailureStaysBlocking() async {
        let client = ScriptedNotebookClient(entries: [])
        await client.failFetches()
        let model = makeModel(client)

        await model.load().value

        #expect(model.allEntries.isEmpty)
        #expect(model.blockingLoadError != nil)
        #expect(model.refreshFailure == nil)
    }

    /// Relaunch: nothing is in memory to retain, so a 500 used to produce a blank
    /// failure screen over a notebook that was sitting on disk the whole time.
    @Test("a failed first load after relaunch shows the cached notebook, not a blank screen")
    func coldLoadFailureRestoresCachedNotebook() async throws {
        let container = try makeModelTestContainer()

        // A previous session cached the notebook for this account.
        let warm = ScriptedNotebookClient(entries: NotebookEntry.previewEntries)
        let warmRepo = NotebookRepository(
            apiClient: warm, accountId: "account-a", modelContainer: container
        )
        await NotebookModel(repository: warmRepo).load().value

        // Relaunch: a brand-new repository (empty memory cache) and a server
        // that answers 500 rather than going offline.
        let cold = ScriptedNotebookClient(entries: [])
        await cold.failFetches()
        let coldRepo = NotebookRepository(
            apiClient: cold, accountId: "account-a", modelContainer: container
        )
        let model = NotebookModel(repository: coldRepo)
        await model.load().value

        #expect(model.allEntries.count == NotebookEntry.previewEntries.count)
        #expect(model.refreshFailure != nil)      // said out loud…
        #expect(model.blockingLoadError == nil)   // …but not instead of the notes
    }

    /// The fallback reads an account-scoped key, so it can never hand account B
    /// account A's notes.
    @Test("the cached fallback is account-scoped")
    func cachedFallbackIsAccountScoped() async throws {
        let container = try makeModelTestContainer()
        let warm = ScriptedNotebookClient(entries: NotebookEntry.previewEntries)
        await NotebookModel(repository: NotebookRepository(
            apiClient: warm, accountId: "account-a", modelContainer: container
        )).load().value

        let cold = ScriptedNotebookClient(entries: [])
        await cold.failFetches()
        let otherAccount = NotebookModel(repository: NotebookRepository(
            apiClient: cold, accountId: "account-b", modelContainer: container
        ))
        await otherAccount.load().value

        #expect(otherAccount.allEntries.isEmpty)
        #expect(otherAccount.blockingLoadError != nil)
    }
}

private func makeModelTestContainer() throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}

// MARK: - Scripted client

private struct ScriptedEntriesWrap: Encodable {
    let entries: [NotebookEntry]
}

/// A notebook client the test drives: it can be told to fail, and it can be held
/// mid-request so the in-flight state is observable without sleeping on a guess.
private actor ScriptedNotebookClient: APIClientProtocol {
    private let entries: [NotebookEntry]
    private var shouldFail = false
    private var isHeld = false
    private var inFlight = false

    init(entries: [NotebookEntry]) {
        self.entries = entries
    }

    func failFetches() { shouldFail = true }
    func succeedFetches() { shouldFail = false }
    func hold() { isHeld = true }
    func release() { isHeld = false }
    func isRequestInFlight() -> Bool { inFlight }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        inFlight = true
        defer { inFlight = false }
        // Actor reentrancy is the point: `release()` runs during this suspension.
        while isHeld {
            try? await Task.sleep(for: .milliseconds(2))
        }
        if shouldFail {
            throw AppError.server(code: "boom", message: "notebook unavailable", requestId: nil)
        }
        let data = try JSONCoding.encoder.encode(ScriptedEntriesWrap(entries: entries))
        return try JSONCoding.decoder.decode(T.self, from: data)
    }
}

// MARK: - NotebookEntry effectiveTags

@Suite("NotebookEntry — effectiveTags")
struct NotebookEntryEffectiveTagsTests {

    @Test("effectiveTags returns empty when tags is nil")
    func effectiveTagsNil() {
        let entry = NotebookEntry(
            entryId: "x", bookId: "b", chapterId: nil, type: .note,
            content: nil, quote: nil, createdAt: "2026-01-01T00:00:00Z",
            updatedAt: "2026-01-01T00:00:00Z",
            bookTitle: nil, chapterTitle: nil, chapterNumber: nil, tags: nil
        )
        #expect(entry.effectiveTags.isEmpty)
    }

    @Test("effectiveTags filters whitespace-only tags")
    func effectiveTagsFiltersWhitespace() {
        let entry = NotebookEntry(
            entryId: "x", bookId: "b", chapterId: nil, type: .note,
            content: nil, quote: nil, createdAt: "2026-01-01T00:00:00Z",
            updatedAt: "2026-01-01T00:00:00Z",
            bookTitle: nil, chapterTitle: nil, chapterNumber: nil, tags: ["   ", "valid", ""]
        )
        #expect(entry.effectiveTags == ["valid"])
    }

    @Test("effectiveTags preserves non-empty tags")
    func effectiveTagsPreservesValid() {
        let entry = NotebookEntry(
            entryId: "x", bookId: "b", chapterId: nil, type: .note,
            content: nil, quote: nil, createdAt: "2026-01-01T00:00:00Z",
            updatedAt: "2026-01-01T00:00:00Z",
            bookTitle: nil, chapterTitle: nil, chapterNumber: nil, tags: ["alpha", "beta"]
        )
        #expect(entry.effectiveTags == ["alpha", "beta"])
    }
}

// MARK: - NotebookEntry decoding evolution

@Suite("NotebookEntry — server evolution")
struct NotebookEntryEvolutionTests {

    @Test("unknown entry type decodes to .unknown without crashing")
    func unknownType() throws {
        let json = """
        {
          "entryId": "e1",
          "bookId": "b1",
          "type": "future_type_xyz",
          "createdAt": "2026-07-01T00:00:00Z",
          "updatedAt": "2026-07-01T00:00:00Z"
        }
        """
        let entry = try JSONCoding.decoder.decode(
            NotebookEntry.self,
            from: json.data(using: .utf8)!
        )
        if case .unknown(let raw) = entry.type {
            #expect(raw == "future_type_xyz")
        } else {
            Issue.record("Expected .unknown, got \(entry.type)")
        }
    }

    @Test("extra JSON fields are ignored")
    func extraFields() throws {
        let json = """
        {
          "entryId": "e2",
          "bookId": "b2",
          "type": "note",
          "content": "hello",
          "createdAt": "2026-07-01T00:00:00Z",
          "updatedAt": "2026-07-01T00:00:00Z",
          "futureField": "someValue",
          "anotherFuture": 42
        }
        """
        let entry = try JSONCoding.decoder.decode(
            NotebookEntry.self,
            from: json.data(using: .utf8)!
        )
        #expect(entry.content == "hello")
    }

    @Test("optional fields default to nil when absent")
    func optionalFieldsAbsent() throws {
        let json = """
        {
          "entryId": "e3",
          "bookId": "b3",
          "type": "bookmark",
          "createdAt": "2026-07-01T00:00:00Z",
          "updatedAt": "2026-07-01T00:00:00Z"
        }
        """
        let entry = try JSONCoding.decoder.decode(
            NotebookEntry.self,
            from: json.data(using: .utf8)!
        )
        #expect(entry.chapterId == nil)
        #expect(entry.content == nil)
        #expect(entry.quote == nil)
        #expect(entry.bookTitle == nil)
        #expect(entry.chapterNumber == nil)
        #expect(entry.tags == nil)
    }

    @Test("NotebookResponse decodes lossily — one bad element is dropped")
    func lossyDecoding() throws {
        let json = """
        {
          "entries": [
            {
              "entryId": "good",
              "bookId": "b1",
              "type": "note",
              "createdAt": "2026-07-01T00:00:00Z",
              "updatedAt": "2026-07-01T00:00:00Z"
            },
            null,
            {
              "entryId": "also-good",
              "bookId": "b2",
              "type": "bookmark",
              "createdAt": "2026-07-01T00:00:00Z",
              "updatedAt": "2026-07-01T00:00:00Z"
            }
          ]
        }
        """
        let resp = try JSONCoding.decoder.decode(
            NotebookResponse.self,
            from: json.data(using: .utf8)!
        )
        // null entry dropped; two valid entries survive
        #expect(resp.entries.count == 2)
        #expect(resp.entries.map(\.entryId) == ["good", "also-good"])
    }
}
