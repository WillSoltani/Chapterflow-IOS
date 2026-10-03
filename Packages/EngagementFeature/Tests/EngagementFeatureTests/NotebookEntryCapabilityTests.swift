import Foundation
import Models
import Testing
@testable import EngagementFeature

/// W3-NOTEBOOK (CR2-unaudited-surfaces-and-residual-contract-04) — the detail
/// sheet offers Edit and Delete only where the server can apply them.
///
/// At the base `NotebookEntryDetailSheet` always drew both. The W1 route
/// (BACKEND e37a8b2, `notebook/route.ts`) PATCHes `content`/`tags` onto a
/// first-class `note:<uuid>` only (`unsupported_update` for `bookmark:`/
/// `capture:`, `entry_read_only` for derived ids) and DELETEs a highlight or a
/// first-class entry; derived entries are read-only, and GET marks each entry
/// `mutable`. The deployed `ef6f6a7ee` route sends no `mutable` and deletes only
/// highlights.
@Suite("Notebook entry capability")
struct NotebookEntryCapabilityTests {

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let id: String
        let type: NotebookEntryType
        let mutable: Bool?
        let canEdit: Bool
        let canDelete: Bool
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(name: "first-class note", id: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a", type: .note,
             mutable: true, canEdit: true, canDelete: true),
        Case(name: "derived note", id: "note:atomic-habits:3", type: .note,
             mutable: false, canEdit: false, canDelete: false),
        Case(name: "derived note, mutable unknown", id: "note:atomic-habits:3", type: .note,
             mutable: nil, canEdit: false, canDelete: false),
        Case(name: "derived note claiming mutable", id: "note:atomic-habits:3", type: .note,
             mutable: true, canEdit: false, canDelete: false),
        Case(name: "derived bookmark", id: "bookmark:atomic-habits:3:0", type: .bookmark,
             mutable: false, canEdit: false, canDelete: false),
        Case(name: "commitment", id: "commitment:c-42", type: .commitment,
             mutable: nil, canEdit: false, canDelete: false),
        Case(name: "highlight, mutable absent (deployed route)", id: "highlight:9b2e4c1a-0d3f-4a5b-8c6d-7e8f9a0b1c2d",
             type: .highlight, mutable: nil, canEdit: false, canDelete: true),
        Case(name: "highlight, mutable", id: "highlight:9b2e4c1a-0d3f-4a5b-8c6d-7e8f9a0b1c2d",
             type: .highlight, mutable: true, canEdit: false, canDelete: true),
        Case(name: "bookmark:<uuid>", id: "bookmark:0c1d2e3f-4a5b-6c7d-8e9f-a0b1c2d3e4f5", type: .bookmark,
             mutable: true, canEdit: false, canDelete: true),
        Case(name: "capture:<id>", id: "capture:7E1B9C2A-4D3F-4A5B-8C6D-7E8F9A0B1C2D", type: .capture,
             mutable: true, canEdit: false, canDelete: true),
        Case(name: "first-class note, mutable false", id: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a", type: .note,
             mutable: false, canEdit: false, canDelete: false),
        Case(name: "first-class note, mutable unknown", id: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a", type: .note,
             mutable: nil, canEdit: false, canDelete: false),
        Case(name: "highlight, mutable false", id: "highlight:9b2e4c1a-0d3f-4a5b-8c6d-7e8f9a0b1c2d",
             type: .highlight, mutable: false, canEdit: false, canDelete: false),
    ]

    @Test("Edit/Delete offered exactly per Invariant 20", arguments: cases)
    func actionsFollowTheServerRepresentation(_ testCase: Case) {
        let entry = NotebookEntry(
            entryId: testCase.id, bookId: "atomic-habits", chapterId: nil, type: testCase.type,
            content: "text", quote: nil, createdAt: "2026-10-01T12:00:00.000Z",
            updatedAt: "2026-10-01T12:00:00.000Z", chapterNumber: 3, mutable: testCase.mutable
        )

        let capability = NotebookEntryCapability(entry: entry)

        #expect(capability.canEdit == testCase.canEdit)
        #expect(capability.canDelete == testCase.canDelete)
    }

    @Test("a book-level note shows no Chapter navigation; a chapter note does")
    func bookLevelNoteHasNoChapterNavigation() {
        let bookLevel = NotebookEntry(
            entryId: "note:6f1c2a4e-2b1d-4c0e-9d7a-1f2e3d4c5b6a", bookId: "atomic-habits", chapterId: nil,
            type: .note, content: "Q / A", quote: nil, createdAt: "2026-10-01T12:00:00.000Z",
            updatedAt: "2026-10-01T12:00:00.000Z", chapterTitle: nil, chapterNumber: nil,
            tags: ["ai-answer"], mutable: true
        )
        let inChapter = NotebookEntry(
            entryId: "note:0a1b2c3d-2b1d-4c0e-9d7a-1f2e3d4c5b6a", bookId: "atomic-habits", chapterId: nil,
            type: .note, content: "x", quote: nil, createdAt: "2026-10-01T12:00:00.000Z",
            updatedAt: "2026-10-01T12:00:00.000Z", chapterNumber: 3, mutable: true
        )

        #expect(NotebookEntryCapability(entry: bookLevel).showsChapterNavigation == false)
        #expect(NotebookEntryCapability(entry: inChapter).showsChapterNavigation)
    }
}
