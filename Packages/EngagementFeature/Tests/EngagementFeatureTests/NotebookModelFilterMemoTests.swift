import Foundation
import Models
import Testing
@testable import EngagementFeature

/// W3-NOTEBOOK (CR2-persistence-schema-and-data-actors-08) — the filtered list
/// is computed once per change of its inputs, and ordered by time.
///
/// At the base `filteredEntries` was a computed property: every read re-filtered,
/// lowercased and sorted every entry, and it sorted the ISO strings, so
/// "09:00:00.500Z" (later) sorted after "09:00:00Z" ('.' < 'Z').
@Suite("NotebookModel — filter memo")
@MainActor
struct NotebookModelFilterMemoTests {

    private static func entry(_ id: String, updatedAt: String, content: String = "text") -> NotebookEntry {
        NotebookEntry(
            entryId: id, bookId: "deep-work", chapterId: nil, type: .note, content: content, quote: nil,
            createdAt: updatedAt, updatedAt: updatedAt, tags: ["focus"]
        )
    }

    private static func model(_ entries: [NotebookEntry]) -> NotebookModel {
        let model = NotebookModel(repository: .preview)
        model.seedForPreview(entries: entries, state: .loaded)
        return model
    }

    @Test("100 reads with unchanged inputs run the filter once (counter seam); a change recomputes")
    func unchangedInputsRunTheFilterOnce() {
        let model = Self.model(NotebookEntry.previewEntries)
        let before = model.filterComputationCount

        for _ in 0..<100 { _ = model.filteredEntries }
        #expect(model.filterComputationCount == before + 1)

        model.searchText = "habit"
        for _ in 0..<10 { _ = model.filteredEntries }
        #expect(model.filterComputationCount == before + 2)

        model.selectedTags = ["focus"]
        _ = model.filteredEntries
        model.selectedTypeFilter = .highlight
        _ = model.filteredEntries
        #expect(model.filterComputationCount == before + 4)

        model.seedForPreview(entries: Array(NotebookEntry.previewEntries.prefix(2)), state: .loaded)
        _ = model.filteredEntries
        _ = model.filteredEntries
        #expect(model.filterComputationCount == before + 5)
    }

    @Test("ordering uses parsed dates for 09:00:00Z vs 09:00:00.500Z, ties broken by id")
    func orderingUsesParsedDates() {
        let model = Self.model([
            Self.entry("note:a", updatedAt: "2026-10-01T09:00:00Z"),
            Self.entry("note:c", updatedAt: "2026-10-01T08:59:59Z"),
            Self.entry("note:b", updatedAt: "2026-10-01T09:00:00.500Z"),
            Self.entry("note:e", updatedAt: "2026-10-01T09:00:00.000Z"),
        ])

        #expect(model.filteredEntries.map(\.entryId) == ["note:b", "note:a", "note:e", "note:c"])
    }

    @Test("a change to the entries recomputes with the same inputs otherwise")
    func entriesChangeRecomputes() {
        let model = Self.model([Self.entry("note:a", updatedAt: "2026-10-01T09:00:00Z", content: "alpha")])
        model.searchText = "beta"
        #expect(model.filteredEntries.isEmpty)

        model.seedForPreview(
            entries: [Self.entry("note:b", updatedAt: "2026-10-01T09:00:00Z", content: "beta")],
            state: .loaded
        )

        #expect(model.filteredEntries.map(\.entryId) == ["note:b"])
    }
}
