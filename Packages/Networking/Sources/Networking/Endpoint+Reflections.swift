import Foundation

// MARK: - Reflection endpoints

public extension Endpoints {

    /// `GET /book/me/reflections/{bookId}/{n}` → `{ reflections: [...] }`.
    static func getReflections(bookId: String, chapterN: Int) -> Endpoint {
        Endpoint(method: .get, path: "/book/me/reflections/\(bookId.pathSegment)/\(chapterN)", requiresAuth: true)
    }

    /// `POST /book/me/reflections/{bookId}/{n}` with exactly
    /// `{"exampleId", "reflectionText"}`, the keys the route reads (deployed
    /// `ef6f6a7ee` `route.ts:49-66`; W1-BE-NOTEBOOK `reflection-core.ts`
    /// `parseReflectionSubmitInput`). The text is trimmed as the server trims
    /// it, and never truncated, padded or otherwise rewritten.
    static func postReflection(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        text: String
    ) throws -> Endpoint {
        struct Body: Encodable {
            let exampleId: String
            let reflectionText: String
        }
        return try Endpoint(
            method: .post,
            path: "/book/me/reflections/\(bookId.pathSegment)/\(chapterN)",
            body: Body(exampleId: exampleId, reflectionText: text.trimmingCharacters(in: .whitespacesAndNewlines))
        )
    }

    /// `POST /book/me/reflections/{bookId}/{n}/feedback` with `{exampleId,
    /// reflectionText}` plus only the optional prompt keys the route reads
    /// (`scenario`, `whatToDo`, `whyItMatters`, `chapterTitle`; feedback
    /// `route.ts`). A `nil` key is left out.
    ///
    /// The route answers either a cached `200 application/json`
    /// `{feedbackText, cached: true}` (deployed `ef6f6a7ee` `route.ts:108-113`)
    /// or a `200 text/event-stream` (`:230-236`), so this endpoint opts in to
    /// ``Endpoint/streamAcceptsJSONReply``: through `streamEvents(_:)` the JSON
    /// reply arrives as one ``ServerSentEvent/jsonReplyType`` event.
    static func requestReflectionFeedback(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        reflectionText: String,
        scenario: String? = nil,
        whatToDo: String? = nil,
        whyItMatters: String? = nil,
        chapterTitle: String? = nil
    ) throws -> Endpoint {
        struct Body: Encodable {
            let exampleId: String
            let reflectionText: String
            let scenario: String?
            let whatToDo: String?
            let whyItMatters: String?
            let chapterTitle: String?
        }
        return try Endpoint(
            method: .post,
            path: "/book/me/reflections/\(bookId.pathSegment)/\(chapterN)/feedback",
            body: Body(
                exampleId: exampleId,
                reflectionText: reflectionText.trimmingCharacters(in: .whitespacesAndNewlines),
                scenario: scenario,
                whatToDo: whatToDo,
                whyItMatters: whyItMatters,
                chapterTitle: chapterTitle
            ),
            streamAcceptsJSONReply: true
        )
    }
}
