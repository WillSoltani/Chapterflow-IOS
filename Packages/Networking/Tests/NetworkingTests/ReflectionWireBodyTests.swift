import Foundation
import Testing
@testable import Networking

// CL-114, invariants 1 and 3: the reflection bodies carry exactly the keys the
// routes read.
//
// Save: the deployed route (backend-ref ef6f6a7ee,
// app/app/api/book/me/reflections/[bookId]/[chapterNumber]/route.ts:49-66) reads
// `body.exampleId` and `body.reflectionText`, both trimmed, and refuses 400
// `invalid_example_id` / `empty_reflection` (< 20 trimmed characters). The
// W1-BE-NOTEBOOK route (backend base e2326db, same path, `route.ts:87` via
// `_lib/reflection-core.ts` `parseReflectionSubmitInput`) reads the same two keys.
//
// Feedback: `.../[chapterNumber]/feedback/route.ts` (POST at :30) reads
// `exampleId`, `reflectionText`, `scenario`, `whatToDo`, `whyItMatters` and
// `chapterTitle`, and nothing else.

private func bodyObject(_ endpoint: Endpoint) throws -> [String: Any] {
    let data = try #require(endpoint.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite("CL-114: reflection request bodies")
struct ReflectionWireBodyTests {

    /// Target A.
    @Test("save sends exactly {exampleId, reflectionText}: the text trimmed, never truncated or rewritten")
    func reflectionPostSendsExampleIdAndReflectionText() throws {
        let endpoint = try Endpoints.postReflection(
            bookId: "atomic-habits",
            chapterN: 3,
            exampleId: "ex-cue-2",
            text: "  I stack the cue onto brushing my teeth.\n"
        )
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/reflections/atomic-habits/3")
        #expect(endpoint.requiresAuth)

        let body = try bodyObject(endpoint)
        #expect(Set(body.keys) == ["exampleId", "reflectionText"])
        #expect(body["exampleId"] as? String == "ex-cue-2")
        #expect(body["reflectionText"] as? String == "I stack the cue onto brushing my teeth.")

        // A long text with inner whitespace and non-ASCII is sent as written.
        let long = String(repeating: "Habits compound — “1% better”\n\tevery day. ", count: 120)
        let longBody = try bodyObject(
            Endpoints.postReflection(bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2", text: long)
        )
        #expect(longBody["reflectionText"] as? String == long.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(Set(longBody.keys) == ["exampleId", "reflectionText"])
    }

    /// Target B.
    @Test("feedback sends {exampleId, reflectionText} plus only the optional keys the route reads")
    func feedbackBuilderSendsExampleIdAndReflectionText() throws {
        let bare = try Endpoints.requestReflectionFeedback(
            bookId: "atomic-habits",
            chapterN: 3,
            exampleId: "ex-cue-2",
            reflectionText: " I stack the cue onto brushing my teeth. "
        )
        #expect(bare.method == .post)
        #expect(bare.path == "/book/me/reflections/atomic-habits/3/feedback")
        let bareBody = try bodyObject(bare)
        #expect(Set(bareBody.keys) == ["exampleId", "reflectionText"])
        #expect(bareBody["exampleId"] as? String == "ex-cue-2")
        #expect(bareBody["reflectionText"] as? String == "I stack the cue onto brushing my teeth.")

        let full = try bodyObject(
            Endpoints.requestReflectionFeedback(
                bookId: "atomic-habits",
                chapterN: 3,
                exampleId: "ex-cue-2",
                reflectionText: "I stack the cue onto brushing my teeth.",
                scenario: "A new habit after breakfast",
                whatToDo: "Anchor it to an existing cue",
                whyItMatters: "Cues trigger the loop",
                chapterTitle: "The Habit Loop"
            )
        )
        #expect(Set(full.keys) == [
            "exampleId", "reflectionText", "scenario", "whatToDo", "whyItMatters", "chapterTitle",
        ])
        #expect(full["scenario"] as? String == "A new habit after breakfast")
        #expect(full["whatToDo"] as? String == "Anchor it to an existing cue")
        #expect(full["whyItMatters"] as? String == "Cues trigger the loop")
        #expect(full["chapterTitle"] as? String == "The Habit Loop")
        #expect(full["reflectionId"] == nil)
    }
}
