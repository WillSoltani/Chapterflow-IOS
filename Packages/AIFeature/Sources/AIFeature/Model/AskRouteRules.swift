import Foundation
import Networking

// The Ask client's rules that come straight from the deployed route
// (`~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts`): what
// history it keeps, how it cites chapters, and when its daily cap rolls over.

// MARK: - History (Invariant 12)

/// Builds the `history` the Ask route reads from this book's **completed**
/// exchanges (Invariant 12).
///
/// The deployed route keeps only `{role, content}` entries, at most 10 of them,
/// each cut to 1500 characters and all of them to 6000, and it drops leading
/// `assistant` entries (`~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts:57-87`).
/// This builder sends a list the route keeps unchanged:
/// - one exchange is a `user` message (the question) then an `assistant` message
///   (its answer), so the list alternates and starts with `user`;
/// - the newest exchanges that fit are kept, oldest dropped first, whole
///   exchanges only;
/// - each message is at most ``maxMessageLength`` and the list at most
///   ``maxTotalLength``, both measured in UTF-16 code units, which is what the
///   route's JavaScript `.length` and `.slice` count.
///
/// Only answers the server finished (`done`) are ever in the thread, so a partial
/// answer can never be sent back as history.
enum AskHistoryBuilder {
    /// `MAX_HISTORY_TURNS` (`route.ts:57`).
    static let maxMessages = 10
    /// `MAX_TURN_CHARS` (`route.ts:58`).
    static let maxMessageLength = 1500
    /// `MAX_HISTORY_CHARS` (`route.ts:59`).
    static let maxTotalLength = 6000

    /// The history for a follow-up question, or `nil` when there is no completed
    /// exchange (a standalone question, which the route may serve from its cache,
    /// `route.ts:196-249`).
    static func history(from messages: [AskMessage]) -> [AskConversationTurn]? {
        var kept: [[AskConversationTurn]] = []
        var total = 0
        for message in messages.reversed() {
            let question = truncated(message.question)
            let answer = truncated(message.answer)
            guard !question.isEmpty, !answer.isEmpty else { continue }
            let length = question.utf16.count + answer.utf16.count
            guard (kept.count + 1) * 2 <= maxMessages, total + length <= maxTotalLength else { break }
            kept.append([
                AskConversationTurn(role: .user, content: question),
                AskConversationTurn(role: .assistant, content: answer)
            ])
            total += length
        }
        guard !kept.isEmpty else { return nil }
        return kept.reversed().flatMap { $0 }
    }

    /// `text` cut to at most ``maxMessageLength`` UTF-16 code units, never inside
    /// a character (so never between the two halves of a surrogate pair).
    static func truncated(_ text: String) -> String {
        guard text.utf16.count > maxMessageLength else { return text }
        var result = ""
        var length = 0
        for character in text {
            let width = character.utf16.count
            guard length + width <= maxMessageLength else { break }
            result.append(character)
            length += width
        }
        return result
    }
}

// MARK: - Citations (Invariant 15)

/// Finds the chapters an Ask answer cites, from the answer text alone (Invariant 15).
///
/// The stream has no `citations` field on any exit
/// (`~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts:226-232`,
/// `:300-311`). The route's prompt asks the model to cite chapters as
/// "In Chapter 3..." or "[Ch. 3]" (`route.ts:290`), so a chip is shown only for a
/// chapter the final text itself names in one of those forms. When the book's
/// chapter count is known, a number outside `1...chapterCount` is not a chapter of
/// this book and gets no chip. Nothing is ever added that the text does not say.
enum AskCitations {
    // "Chapter 3", "chapter 12", "Ch. 5", "[Ch. 5]", "Ch 5": the number must stand alone.
    private static let pattern = try? NSRegularExpression(
        pattern: #"\b(?:chapter|ch\.?)\s*(\d{1,4})(?![\d.,]\d)"#,
        options: [.caseInsensitive]
    )

    /// The distinct cited chapter numbers, in the order the text first cites them.
    ///
    /// - Parameters:
    ///   - text: The completed answer (never a partial one).
    ///   - chapterCount: The book's chapter count when known; `nil` keeps every
    ///     cited number from 1 up.
    static func chapters(in text: String, chapterCount: Int?) -> [Int] {
        guard let pattern else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<Int>()
        var result: [Int] = []
        for match in pattern.matches(in: text, range: range) {
            guard let numberRange = Range(match.range(at: 1), in: text),
                  let number = Int(text[numberRange]),
                  number >= 1 else { continue }
            if let chapterCount, number > chapterCount { continue }
            if seen.insert(number).inserted {
                result.append(number)
            }
        }
        return result
    }
}

// MARK: - Daily limit (Invariant 27)

/// When the Ask route's daily question cap rolls over (DAILYCAP, Invariant 27).
///
/// The route keys the cap by the UTC date, `new Date().toISOString().slice(0, 10)`
/// (`app/app/api/book/books/[bookId]/ask/route.ts:105` at backend `220cc8ae`), and
/// answers `429 question_limit` once it is spent. Production (`e8ed5bbd6`, `:120`,
/// `:285`) sends no `Retry-After`; the campaign backend (`:35-38`, V2-23) sends
/// `Retry-After` = seconds to the next UTC midnight, the same instant. The reset is
/// computed here either way, never read from the header (V8-02). So the cap resets at
/// the next **00:00 UTC**, which is a local afternoon in the Americas and a local
/// morning in Asia: never "midnight".
enum AskDailyLimit {
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }()

    /// The first 00:00 UTC strictly after `now`.
    static func nextReset(after now: Date) -> Date {
        let startOfToday = utc.startOfDay(for: now)
        return utc.date(byAdding: .day, value: 1, to: startOfToday) ?? startOfToday.addingTimeInterval(86_400)
    }

    /// `reset` as a local clock time ("4:00 PM") in the user's time zone.
    static func localTime(of reset: Date, timeZone: TimeZone, locale: Locale) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = timeZone
        style.locale = locale
        return reset.formatted(style)
    }
}
