import Foundation
import Testing
@testable import Networking

/// Red-team W (askBook follow-up, Invariants 24 and 26): the bytes
/// `Endpoints.askBook` encodes carry only the keys the deployed Ask route reads.
///
/// `~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts` @ `ef6f6a7ee`
/// reads exactly three body keys:
/// - `:46` `const question = typeof body.question === "string" ? body.question.trim() : "";`
/// - `:60` `const rawHistory = Array.isArray(body.history) ? body.history : [];`
/// - `:113` `const chapterNumber = typeof body.chapterNumber === "number" ? body.chapterNumber : null;`
///
/// Nothing reads `context` or `tone`, so no argument to the factory may put either
/// key (or any other) on the wire, and `chapterNumber` travels as a JSON integer
/// only when the caller supplies a chapter.
@Suite("AskBookRequestBodyTests")
struct AskBookRequestBodyTests {

    private static let routeKeys: Set<String> = ["question", "history", "chapterNumber"]

    private static let history = [
        AskConversationTurn(role: .user, content: "First question"),
        AskConversationTurn(role: .assistant, content: "First answer."),
    ]

    private static func encodedBody(_ endpoint: Endpoint) throws -> (json: [String: Any], text: String) {
        let data = try #require(endpoint.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let text = try #require(String(bytes: data, encoding: .utf8))
        return (json, text)
    }

    @Test("with chapter 3 the keys are exactly question and chapterNumber, an integer 3")
    func chapterIsAnInteger() throws {
        let endpoint = try Endpoints.askBook(bookId: "b-ask", question: "What is a habit loop?", chapterNumber: 3)
        let (body, text) = try Self.encodedBody(endpoint)

        #expect(Set(body.keys) == ["question", "chapterNumber"])
        #expect(body["question"] as? String == "What is a habit loop?")
        let number = try #require(body["chapterNumber"] as? NSNumber)
        #expect(number.intValue == 3)
        #expect(!CFNumberIsFloatType(number), "the route checks typeof === \"number\"; the client sends an integer")
        #expect(text.range(of: #""chapterNumber"\s*:\s*3(?![.\d])"#, options: .regularExpression) != nil)
    }

    @Test("with chapter 3 and history the keys are exactly question, history and chapterNumber")
    func chapterWithHistory() throws {
        let endpoint = try Endpoints.askBook(
            bookId: "b-ask", question: "And then?", chapterNumber: 3, conversationHistory: Self.history
        )
        let (body, _) = try Self.encodedBody(endpoint)

        #expect(Set(body.keys) == ["question", "history", "chapterNumber"])
        #expect((body["chapterNumber"] as? NSNumber)?.intValue == 3)
        let history = try #require(body["history"] as? [[String: String]])
        #expect(history == [
            ["role": "user", "content": "First question"],
            ["role": "assistant", "content": "First answer."],
        ])
    }

    @Test("with no chapter there is no chapterNumber key")
    func noChapterNoKey() throws {
        let bare = try Self.encodedBody(Endpoints.askBook(bookId: "b-ask", question: "Q?")).json
        let explicitNil = try Self.encodedBody(
            Endpoints.askBook(bookId: "b-ask", question: "Q?", chapterNumber: nil, conversationHistory: Self.history)
        ).json

        #expect(Set(bare.keys) == ["question"])
        #expect(Set(explicitNil.keys) == ["question", "history"])
    }

    @Test("no input yields a context or tone key, or any key the route does not read")
    func onlyRouteKeys() throws {
        let inputs: [(chapter: Int?, history: [AskConversationTurn]?)] = [
            (nil, nil), (0, nil), (3, nil), (nil, Self.history), (3, Self.history), (nil, []),
        ]
        for input in inputs {
            let endpoint = try Endpoints.askBook(
                bookId: "b-ask", question: "Q?", chapterNumber: input.chapter, conversationHistory: input.history
            )
            let body = try Self.encodedBody(endpoint).json
            #expect(body["context"] == nil)
            #expect(body["tone"] == nil)
            #expect(Set(body.keys).isSubset(of: Self.routeKeys), "unexpected keys \(Set(body.keys).subtracting(Self.routeKeys))")
        }
    }

    @Test("the wire body type holds only the three keys the route reads")
    func bodyTypeHasOnlyRouteKeys() {
        let body = AskBookBody(question: "Q?", history: nil, chapterNumber: 3)
        let labels = Set(Mirror(reflecting: body).children.compactMap(\.label))

        #expect(labels == Self.routeKeys)
    }
}
