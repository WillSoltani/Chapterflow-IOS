import Foundation
import Testing
import Models
import AIFeature
@testable import LibraryFeature

/// CL-122 (SHEET): Book Detail's Ask sheet cannot present without its model.
///
/// At the wave base `BookDetailView` presented Ask with
/// `.sheet(isPresented: $showAskSheet)` over `if let askModel { … }` and wrote both
/// in the same tick (`BookDetailView.swift:126-129`, `:500-501`): when SwiftUI read
/// the sheet body before it observed the model write, the sheet presented EMPTY
/// (AX-02-F5). The race cannot be forced deterministically, so the fix is pinned by
/// construction: the presentation is `sheet(item: $askModel)`, the model is its
/// identity, and no boolean exists that could present without it. The other pins
/// are the hardened accessibility-matrix certificate and the AX-02-F5 ledger row.
@MainActor
@Suite("Book Detail Ask presentation")
struct BookDetailAskPresentationTests {

    private static func source() throws -> String {
        try CatalogProvenanceBannerTests.viewSource("BookDetailView.swift")
    }

    @Test("Ask is presented by the model's identity, never by a boolean plus an optional")
    func askSheetIsItemBound() throws {
        let source = try Self.source()
        // W8-IOS-SERVER-PARITY (V8-01, authorized replacement): still item-bound, and the
        // sheet's dismissal now carries the Ask hand-off.
        #expect(source.contains(".sheet(item: $askModel, onDismiss: runAskHandOff) { askModel in"))
        #expect(!source.contains("showAskSheet"), "no boolean can present Ask without its model")
        #expect(!source.contains("if let askModel"), "the sheet body never branches on a missing model")
    }

    /// W8-IOS-SERVER-PARITY (V8-01, red-team C): after a 403 `book_not_accessible` the
    /// sheet offers Start Reading or Unlock Book. Tapping it only records the hand-off and
    /// closes the sheet; the start or the paywall runs from the sheet's `onDismiss`, never
    /// while the sheet is up (a paywall or the reader cannot present over it).
    @Test("the Ask sheet's way forward runs only after the sheet has dismissed")
    func theWayForwardRunsAfterTheSheetDismisses() throws {
        let source = try Self.source()
        let presenter = try Self.body(of: "private func presentAskSheet(", in: source)
        #expect(presenter.contains("am.accessRoute = "), "Book Detail offers the sheet a way forward")
        #expect(!presenter.contains("performAskHandOff"), "the route records the hand-off; it never runs it")
        #expect(!presenter.contains("performPrimaryAction"), "the route never starts or unlocks while the sheet is up")

        let handOff = try Self.body(of: "private func runAskHandOff()", in: source)
        #expect(handOff.contains("model.performAskHandOff("))
        #expect(source.components(separatedBy: "performAskHandOff(").count - 1 == 1, "the dismissal hand-off is the only caller")
        #expect(source.components(separatedBy: "runAskHandOff").count - 1 == 2, "defined once, run only by the sheet's onDismiss")
    }

    /// The text of the function whose declaration starts with `signature`, up to its closing brace.
    private static func body(of signature: String, in source: String) throws -> Substring {
        let start = try #require(source.range(of: signature), "no \(signature)")
        let end = try #require(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex), "no end of \(signature)")
        return source[start.lowerBound..<end.upperBound]
    }

    @Test("Book Detail has exactly one Ask entry point (OD-19: one place to switch Ask off)")
    func oneAskEntryPoint() throws {
        let source = try Self.source()
        let calls = source.components(separatedBy: "presentAskSheet(selectionContext: nil)").count - 1
        #expect(calls == 1)
        #expect(source.components(separatedBy: "AskTheBookSheet(").count - 1 == 1)
    }

    @Test("each presentation is a new item, so a second tap presents a fresh, populated sheet")
    func eachPresentationIsItsOwnItem() {
        let repository = FakeAIRepository(delay: 0)
        let first = BookDetailView.makeAskModel(bookId: "b-1", manifest: nil, repository: repository, selectionContext: nil)
        let second = BookDetailView.makeAskModel(bookId: "b-1", manifest: nil, repository: repository, selectionContext: nil)
        #expect(first.id != second.id)
        #expect(first.id == ObjectIdentifier(first))
    }

    @Test("the Ask model carries the manifest's title and chapter count and the account repository")
    func askModelCarriesTheBook() {
        let repository = FakeAIRepository(delay: 0, accountID: "acct-detail")
        let manifest = Self.manifest(chapters: 2, chapterCount: 12)
        let model = BookDetailView.makeAskModel(
            bookId: "b-atomic-habits",
            manifest: manifest,
            repository: repository,
            selectionContext: nil
        )
        #expect(model.bookId == "b-atomic-habits")
        #expect(model.bookTitle == "Atomic Habits")
        #expect(model.chapterCount == 12, "the server's count wins over the chapters listed")
        #expect(model.accountID == "acct-detail")
        #expect(model.historyContainer == nil, "a repository with no account store keeps the thread in memory")
    }

    @Test("an unknown chapter count is unknown, never zero")
    func unknownChapterCountIsUnknown() {
        let repository = FakeAIRepository(delay: 0)
        let listed = BookDetailView.makeAskModel(
            bookId: "b", manifest: Self.manifest(chapters: 3, chapterCount: nil), repository: repository, selectionContext: nil
        )
        let unknown = BookDetailView.makeAskModel(
            bookId: "b", manifest: Self.manifest(chapters: 0, chapterCount: nil), repository: repository, selectionContext: nil
        )
        let noManifest = BookDetailView.makeAskModel(bookId: "b", manifest: nil, repository: repository, selectionContext: nil)
        #expect(listed.chapterCount == 3)
        #expect(unknown.chapterCount == nil)
        #expect(noManifest.chapterCount == nil)
        #expect(noManifest.bookTitle == nil)
    }

    private static func manifest(chapters: Int, chapterCount: Int?) -> BookManifest {
        BookManifest(
            bookId: "b-atomic-habits",
            title: "Atomic Habits",
            author: "James Clear",
            categories: [],
            tags: [],
            cover: nil,
            variantFamily: .emh,
            chapters: (0..<chapters).map {
                BookManifestChapter(
                    chapterId: "ch-\($0 + 1)",
                    number: $0 + 1,
                    title: "Chapter \($0 + 1)",
                    readingTimeMinutes: 10,
                    chapterKey: nil,
                    quizKey: nil
                )
            },
            chapterCount: chapterCount
        )
    }
}
