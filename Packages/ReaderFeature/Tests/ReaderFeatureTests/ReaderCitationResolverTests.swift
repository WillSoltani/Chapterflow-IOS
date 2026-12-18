import Testing
@testable import ReaderFeature

// CL-082 (OD-10) — a citation resolves to a block only by an unambiguous,
// folded snippet match. It never guesses: no match and several matches are both
// `nil`, and the caller then stays at chapter level with no wash.

@Suite("Reader citation resolver (CL-082)")
struct ReaderCitationResolverTests {

    private static let blocks = [
        "The Surprising Power of Atomic Habits",
        "Small habits might seem insignificant at first, but tiny **1% improvements** compound.",
        "Key Takeaways",
        "Habits are the compound interest of self-improvement.",
        "You do not rise to the level of your goals.",
    ]

    @Test("a unique folded match returns that block")
    func uniqueMatchReturnsItsIndex() {
        #expect(ReaderCitationResolver.blockIndex(
            for: "Habits are the compound interest of self-improvement.", in: Self.blocks
        ) == 3)
        // A quoted part of a block is that block.
        #expect(ReaderCitationResolver.blockIndex(for: "tiny 1% improvements", in: Self.blocks) == 1)
    }

    @Test("case, whitespace and punctuation differences still match")
    func foldingStillMatches() {
        #expect(ReaderCitationResolver.blockIndex(
            for: "  HABITS are the\ncompound   interest of self improvement ", in: Self.blocks
        ) == 3)
        #expect(ReaderCitationResolver.blockIndex(
            for: "\u{201C}You do NOT rise to the level of your goals\u{201D}", in: Self.blocks
        ) == 4)
        // Markdown emphasis and a dropped full stop.
        #expect(ReaderCitationResolver.blockIndex(
            for: "but tiny 1% improvements compound", in: Self.blocks
        ) == 1)
    }

    @Test("no match is nil")
    func noMatchIsNil() {
        #expect(ReaderCitationResolver.blockIndex(for: "Environment design beats motivation", in: Self.blocks) == nil)
        // Whole words only: "habit" is not a match inside "habits".
        #expect(ReaderCitationResolver.blockIndex(for: "habit", in: Self.blocks) == nil)
        // Nothing to match on.
        #expect(ReaderCitationResolver.blockIndex(for: " … ", in: Self.blocks) == nil)
        #expect(ReaderCitationResolver.blockIndex(for: "Habits", in: [String]()) == nil)
    }

    @Test("two matching blocks are nil, never the first")
    func ambiguousMatchIsNil() {
        // "habits" is in blocks 0, 1 and 3; "compound" in blocks 1 and 3.
        #expect(ReaderCitationResolver.blockIndex(for: "habits", in: Self.blocks) == nil)
        #expect(ReaderCitationResolver.blockIndex(for: "compound", in: Self.blocks) == nil)
        let repeated = ["Start small.", "Then: start small!", "Other text"]
        #expect(ReaderCitationResolver.blockIndex(for: "start small", in: repeated) == nil)
    }
}
