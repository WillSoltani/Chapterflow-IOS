import Foundation

/// Resolves a citation snippet to the one chapter block it quotes (OD-10:
/// client-side snippet resolution, no backend field).
///
/// The deployed Ask stream carries no citation and no passage (`ask/route.ts`
/// emits only `token`, `done` and `error` events), so the only snippet the reader
/// holds honestly is the passage the reader asked about. This maps that text to
/// a block index, and it never guesses:
/// - case, whitespace and punctuation are folded on both sides, so a quote with
///   straight instead of curly quotes, a re-flowed line break, markdown emphasis
///   or a dropped trailing full stop still matches;
/// - a block matches when its folded text contains the folded snippet as whole
///   words (so "habit" never matches inside "habits");
/// - exactly one matching block is an answer; none, or more than one, is `nil`.
///
/// A `nil` is a chapter-level citation: the caller opens the chapter with no
/// wash and claims no passage.
public enum ReaderCitationResolver {

    /// The index of the one block of `texts` whose folded text contains the
    /// folded `snippet`, or `nil` when no block does, several do, or the
    /// snippet folds to nothing.
    public static func blockIndex(for snippet: String, in texts: [String]) -> Int? {
        let folded = fold(snippet)
        guard !folded.isEmpty else { return nil }
        let needle = " \(folded) "
        var found: Int?
        for (index, text) in texts.enumerated() where " \(fold(text)) ".contains(needle) {
            guard found == nil else { return nil }  // ambiguous: never pick one
            found = index
        }
        return found
    }

    /// The same resolution over a chapter's blocks, by the text
    /// each block shows (the text the long-press "Ask about this" quotes).
    public static func blockIndex(for snippet: String, in blocks: [ReaderBlock]) -> Int? {
        blockIndex(for: snippet, in: blocks.map(\.plainText))
    }

    /// Lowercased, with every run of whitespace, punctuation or symbols reduced
    /// to one space, and trimmed. Letters and digits (diacritics included) are kept.
    static func fold(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var pendingSpace = false
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        return out
    }
}
