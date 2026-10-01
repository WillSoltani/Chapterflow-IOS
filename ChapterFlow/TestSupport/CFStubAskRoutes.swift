#if DEBUG
import Foundation

// swiftlint:disable line_length
/// The hermetic Ask-the-Book route for XCUITests (W2-AI-ASK, CL-006).
///
/// ``CFStubURLProtocol`` asks it before ``CFStubRoutes``: the table's
/// longest-prefix match would otherwise answer `POST /book/books/{id}/ask` with
/// the book manifest served for `/book/books/b-atomic-habits` (method `nil`) —
/// a `200 application/json` body that hid the fact that the client could not
/// read the real route at all. It answers `nil` for every other request, so no
/// other journey's server changes.
///
/// It serves the DEPLOYED shapes, quoted from
/// `~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts` @ `ef6f6a7ee`:
///  • `200 text/event-stream` (`:237-244`): the cached exit's framing (`:209-235`),
///    the answer in ~3-word `{"type":"token","text":…}` events, each
///    `data: <json>\n\n`, then `data: {"type":"done"}\n\n`. Delivered in one chunk,
///    as a buffering proxy would deliver it.
///  • With `CF_STUB_ASK_LIMIT=1`: `429` with the `question_limit` envelope
///    (`:101-104` / `:266-269` via `bookErr`, `_lib/http.ts:141-153`). The route
///    sends no `Retry-After` on it.
nonisolated enum CFStubAskRoutes {

    static let limitEnvironmentKey = "CF_STUB_ASK_LIMIT"

    static func response(for path: String, method: String) -> CFStubRoutes.Response? {
        guard method == "POST", isAskPath(path) else { return nil }
        if ProcessInfo.processInfo.environment[limitEnvironmentKey] == "1" {
            return CFStubRoutes.Response(
                statusCode: 429,
                body: Data(questionLimitEnvelope.utf8),
                contentType: "application/json",
                cachePolicy: .notAllowed
            )
        }
        return CFStubRoutes.Response(
            statusCode: 200,
            body: Data(answerStream.utf8),
            contentType: "text/event-stream",
            cachePolicy: .notAllowed
        )
    }

    /// `/book/books/{bookId}/ask`.
    private static func isAskPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count == 4 && parts[0] == "book" && parts[1] == "books" && parts[3] == "ask"
    }

    /// The answer the journey reads back. It cites chapters the way the route's
    /// prompt asks (`route.ts:290`); the hermetic manifest has two chapters.
    static let answerTokens = [
        "In Chapter 1, ",
        "Clear shows that ",
        "small habits compound ",
        "into remarkable results. ",
        "See also [Ch. 2].",
    ]

    private static var answerStream: String {
        answerTokens.map { #"data: {"type":"token","text":"\#($0)"}"# + "\n\n" }.joined()
            + #"data: {"type":"done"}"# + "\n\n"
    }

    private static let questionLimitEnvelope = #"{"error":{"code":"question_limit","message":"Daily question limit reached (5/day)","requestId":"req-stub-ask-limit"}}"#
}
// swiftlint:enable line_length
#endif
