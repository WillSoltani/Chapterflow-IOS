import Foundation
import Testing
@testable import Models

// MARK: - POST /book/me/books/{bookId}/start — the reply the deployed server sends
//
// CR1-contract-decode-exhaustive-01 (START). The client used to decode this
// reply as `BookStateResponse`, which requires a `state` key the route never
// sends, so every Start Reading on a real account failed with
// `keyNotFound("state")` after the server had already started the book.
//
// Provenance (deployed backend `~/cf-wt/backend-ref` @ ef6f6a7ee):
// `app/app/api/book/me/books/[bookId]/start/route.ts:37-51`
//
//     const response = bookOk({
//       bookId,
//       entitlement: {
//         plan: started.entitlement.plan,
//         proStatus: started.entitlement.proStatus ?? "inactive",
//         freeBookSlots: started.entitlement.freeBookSlots,
//         unlockedBookIds: started.entitlement.unlockedBookIds,
//       },
//       progress: {
//         pinnedBookVersion: started.progress.pinnedBookVersion,
//         currentChapterNumber: started.progress.currentChapterNumber,
//         unlockedThroughChapterNumber: started.progress.unlockedThroughChapterNumber,
//         completedChapters: started.progress.completedChapters,
//       },
//     });
//
// The contract bundle's `start-book.post` success payload
// (`contracts/native-ios/v1/contract-bundle.json`) is thinner: no `proStatus`,
// `pinnedBookVersion` or `completedChapters`. Both must be accepted.

/// The full deployed route body, key for key (`start/route.ts:37-51`).
private let deployedStartBookReply = #"""
{"bookId":"atomic-habits",
 "entitlement":{"plan":"FREE","proStatus":"inactive","freeBookSlots":1,"unlockedBookIds":["atomic-habits"]},
 "progress":{"pinnedBookVersion":3,"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
"""#

@Suite("Start reply — POST /book/me/books/{bookId}/start (start/route.ts:37-51)")
struct StartBookContractTests {

    private func decode(_ json: String) throws -> StartBookResponse {
        try JSONDecoder.chapterFlow.decode(StartBookResponse.self, from: Data(json.utf8))
    }

    @Test("the deployed start body (start/route.ts:37-51) is accepted as a confirmed start")
    func deployedRouteBodyDecodes() throws {
        let reply = try decode(deployedStartBookReply)
        #expect(reply.currentChapterNumber == 1)
    }

    @Test("the bundle's thinner start-book.post success payload is accepted as a confirmed start")
    func bundleSuccessPayloadDecodes() throws {
        let payload = try startBookBundleSuccessPayload()
        let reply = try JSONDecoder.chapterFlow.decode(StartBookResponse.self, from: payload)
        #expect(reply.currentChapterNumber == 1)
    }

    @Test("a resumed start carries the server's cursor, not chapter 1")
    func resumedCursorIsKept() throws {
        let reply = try decode(#"""
        {"bookId":"atomic-habits","entitlement":{"plan":"PRO","proStatus":"active","freeBookSlots":1,"unlockedBookIds":[]},
         "progress":{"pinnedBookVersion":3,"currentChapterNumber":4,"unlockedThroughChapterNumber":4,"completedChapters":[1,2,3]}}
        """#)
        #expect(reply.currentChapterNumber == 4)
    }

    @Test(
        "a 2xx body that names no usable chapter still decodes, with the chapter unknown",
        arguments: [
            #"{}"#,
            #"{"bookId":"atomic-habits"}"#,
            #"{"progress":null}"#,
            #"{"progress":"started"}"#,
            #"{"progress":{}}"#,
            #"{"progress":{"currentChapterNumber":"1"}}"#,
            #"{"progress":{"currentChapterNumber":0}}"#,
            #"{"progress":{"currentChapterNumber":-2}}"#,
            #"[]"#,
            #""ok""#,
            #"null"#,
        ]
    )
    func unnamedChapterIsUnknown(_ json: String) throws {
        let reply = try decode(json)
        #expect(reply.currentChapterNumber == nil)
        #expect(reply == .unreadableBody)
    }

    @Test("the decoded reply round-trips through its own encoding")
    func roundTrips() throws {
        for json in [deployedStartBookReply, #"{}"#] {
            let reply = try decode(json)
            let encoded = try JSONEncoder().encode(reply)
            let again = try JSONDecoder.chapterFlow.decode(StartBookResponse.self, from: encoded)
            #expect(again == reply)
        }
    }
}

/// The `start-book.post` success payload mirrored from the backend registry
/// into `contracts/native-ios/v1/contract-bundle.json`.
private func startBookBundleSuccessPayload() throws -> Data {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let url = root.appending(path: "contracts/native-ios/v1/contract-bundle.json")
    let bundle = try #require(
        try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
    )
    let operations = try #require(bundle["operations"] as? [[String: Any]])
    let operation = try #require(operations.first { $0["id"] as? String == "start-book.post" })
    let fixtures = try #require(operation["fixtures"] as? [String: Any])
    let success = try #require(fixtures["success"] as? [String: Any])
    let payload = try #require(success["payload"] as? [String: Any])
    #expect(payload["kind"] as? String == "json")
    let value = try #require(payload["value"] as? [String: Any])
    // The bundle payload really is the thinner projection this test claims.
    let progress = try #require(value["progress"] as? [String: Any])
    #expect(value["state"] == nil)
    #expect(progress["pinnedBookVersion"] == nil)
    return try JSONSerialization.data(withJSONObject: value)
}
