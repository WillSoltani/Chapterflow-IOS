import Foundation

/// One prior message of an Ask thread, sent as `history` in the body of
/// `POST /book/books/{bookId}/ask`.
///
/// The deployed route keeps only `{"role":"user"|"assistant","content":String}`
/// entries and silently discards any other shape
/// (`~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts:57-87`,
/// filter at `:62-69`), so one exchange is two elements: the question as a
/// `user` message, then its completed answer as an `assistant` message.
/// The route also keeps at most 10 entries, cuts each to 1500 characters and
/// the whole list to 6000, and drops leading `assistant` entries; the caller
/// builds a list that already fits those caps.
public struct AskConversationTurn: Encodable, Sendable, Equatable {
    /// Who wrote the message (`route.ts:68`).
    public enum Role: String, Encodable, Sendable, Equatable {
        case user
        case assistant
    }

    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}
