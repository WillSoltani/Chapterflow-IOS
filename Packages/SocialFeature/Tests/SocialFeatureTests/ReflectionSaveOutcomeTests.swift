import Foundation
import Testing
import CoreKit
@testable import SocialFeature

// CL-114, invariants 6 and 7 (repository half), and the CL-065 `getReflections`
// client half: every answer below is a real HTTP status and body, fed through
// the live `APIClient` and `ErrorMapper` by `SocialHTTPStub`
// (LiveHTTPSurfaceTests.swift). No `AppError` is built by hand.
//
// Wire sources:
// - Deployed POST (backend-ref ef6f6a7ee,
//   app/app/api/book/me/reflections/[bookId]/[chapterNumber]/route.ts): 2xx
//   `bookOk({awarded, amount, alreadyClaimed, reason, balance})` at :136-142, no
//   `reflection` and no text stored; `amount` is
//   `INSIGHT_POINTS_AMOUNTS.reflectionSubmitted` = 5 (lib/flow-points-economy.ts:80)
//   and `reason` is null on a first award (_lib/flow-points-repo.ts:669). The
//   route exports POST only (:28), so a GET is a 405.
// - W1-BE-NOTEBOOK (backend base e2326db, same path): GET at :46-61 returns
//   `{reflections: [...]}`; POST at :71-187 adds `reflection`, the stored item
//   (:177-184), shaped by `_lib/reflection-core.ts`
//   `reflectionItemToChapterReflection`.
// - Refusals: 400 `empty_reflection` (:59-64), 400 `invalid_example_id`
//   (:56-57), 403 `chapter_locked` (:82), 403 `account_deleted`
//   (_lib/account-guard.ts:119-124), 500 `server_error` (_lib/http.ts:316).

private enum Wire {
    static let bookId = "atomic-habits"
    static let chapterN = 3
    static let exampleId = "ex-cue-2"
    static let path = "/book/me/reflections/atomic-habits/3"
    static let post = "POST \(path)"
    static let get = "GET \(path)"
    static let text = "I stack the cue onto brushing my teeth."

    static let deployed2xx = SocialHTTPAnswer(
        200,
        #"{"awarded":true,"amount":5,"alreadyClaimed":false,"reason":null,"balance":125}"#
    )
    static let deployedGet405 = SocialHTTPAnswer(405, "")

    static func item(_ text: String, exampleId: String = exampleId) -> String {
        """
        {"reflectionId":"atomic-habits:3:\(exampleId)","bookId":"atomic-habits","chapterN":3,\
        "exampleId":"\(exampleId)","text":"\(text)","createdAt":"2026-10-01T12:00:00.000Z",\
        "updatedAt":"2026-10-02T08:00:00.000Z","feedbackText":null}
        """
    }

    static func w1Post2xx(_ text: String) -> SocialHTTPAnswer {
        SocialHTTPAnswer(
            200,
            #"{"awarded":false,"amount":0,"alreadyClaimed":true,"reason":"duplicate","balance":125,"reflection":"#
                + item(text) + "}"
        )
    }

    static func w1Get(_ texts: [(exampleId: String, text: String)]) -> SocialHTTPAnswer {
        SocialHTTPAnswer(200, #"{"reflections":["# + texts.map { item($0.text, exampleId: $0.exampleId) }
            .joined(separator: ",") + "]}")
    }

    static func refusal(_ status: Int, _ code: String, _ message: String) -> SocialHTTPAnswer {
        SocialHTTPAnswer(status, #"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"req-s3"}}"#)
    }

    /// The account outbox directory `ReflectionOutbox` opens for `namespace`.
    static func accountDirectory(_ namespace: String) throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appending(path: "com.chapterflow", directoryHint: .isDirectory)
        .appending(path: "accounts", directoryHint: .isDirectory)
        .appending(path: namespace, directoryHint: .isDirectory)
    }
}

@Suite("CL-114: a reflection save reports only what the server established")
struct ReflectionSaveOutcomeTests {

    private func posts(_ host: String) -> [SocialHTTPRequest] {
        SocialHTTPStub.requests(host: host).filter { $0.method == "POST" }
    }

    private func pendingStates(_ repo: LiveSocialRepository) async -> [PendingReflectionItem.SyncState] {
        await repo.getPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN).map(\.syncState)
    }

    /// Target E (repository half).
    @Test("deployed 2xx without `reflection` is accepted as sent, and saved only once the GET returns the text")
    func deployed2xxWithoutReflectionIsAcceptedThenConfirmedByRefetch() async throws {
        let namespace = freshStorageNamespace()
        defer { try? FileManager.default.removeItem(at: Wire.accountDirectory(namespace)) }
        let (repo, host) = try SocialHTTPStub.liveRepository(
            [Wire.post: Wire.deployed2xx, Wire.get: Wire.deployedGet405],
            storageNamespace: namespace
        )

        let outcome = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: Wire.text
        )
        guard case .sentUnconfirmed(let item, let award) = outcome else {
            Issue.record("expected sentUnconfirmed, got \(outcome)")
            return
        }
        #expect(item.syncState == .sent)
        #expect(item.exampleId == Wire.exampleId)
        #expect(item.text == Wire.text)
        #expect(award == ReflectionAward(awarded: true, amount: 5))
        #expect(await pendingStates(repo) == [.sent])

        // The deployed history read is a 405: unknown, so nothing is confirmed.
        await #expect(throws: (any Error).self) {
            _ = try await repo.getReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        }
        #expect(await pendingStates(repo) == [.sent])

        // A load's retry never re-sends a sent item.
        _ = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(posts(host).count == 1)

        // Once the history returns the text for its example, it is the record.
        SocialHTTPStub.setAnswer(Wire.w1Get([(Wire.exampleId, Wire.text)]), for: Wire.get, host: host)
        let listed = try await repo.getReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(listed.map(\.exampleId) == [Wire.exampleId])
        #expect(listed.map(\.text) == [Wire.text])
        #expect(await pendingStates(repo).isEmpty)
    }

    @Test("a history read that lacks a sent item turns it pending again, and the next load re-sends it")
    func historyWithoutTheTextTurnsASentItemPendingAgain() async throws {
        let namespace = freshStorageNamespace()
        defer { try? FileManager.default.removeItem(at: Wire.accountDirectory(namespace)) }
        let (repo, host) = try SocialHTTPStub.liveRepository(
            [Wire.post: Wire.deployed2xx, Wire.get: Wire.w1Get([])],
            storageNamespace: namespace
        )
        _ = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: Wire.text
        )
        #expect(await pendingStates(repo) == [.sent])

        #expect(try await repo.getReflections(bookId: Wire.bookId, chapterN: Wire.chapterN).isEmpty)
        #expect(await pendingStates(repo) == [.pending])

        SocialHTTPStub.setAnswer(Wire.w1Post2xx(Wire.text), for: Wire.post, host: host)
        let after = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(after.isEmpty)
        let resent = try #require(posts(host).last)
        #expect(resent.jsonBody?["exampleId"] as? String == Wire.exampleId)
        #expect(resent.jsonBody?["reflectionText"] as? String == Wire.text)
        #expect(posts(host).count == 2)
    }

    @Test("a W1 2xx carrying `reflection` is saved as that stored item and supersedes the example's queued text")
    func w1SaveCarryingReflectionIsSaved() async throws {
        let namespace = freshStorageNamespace()
        defer { try? FileManager.default.removeItem(at: Wire.accountDirectory(namespace)) }
        let (repo, host) = try SocialHTTPStub.liveRepository([Wire.post: .offline], storageNamespace: namespace)
        let earlier = "An earlier thought about cues, written offline."
        let queued = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: earlier
        )
        guard case .pending = queued else {
            Issue.record("expected pending, got \(queued)")
            return
        }

        SocialHTTPStub.setAnswer(Wire.w1Post2xx(Wire.text), for: Wire.post, host: host)
        let outcome = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: Wire.text
        )
        guard case .saved(let stored, let award) = outcome else {
            Issue.record("expected saved, got \(outcome)")
            return
        }
        #expect(stored.exampleId == Wire.exampleId)
        #expect(stored.text == Wire.text)
        #expect(award == ReflectionAward(awarded: false, amount: 0))
        #expect(await pendingStates(repo).isEmpty)
    }

    /// Target F (repository half; stage 4 adds the composer assertions).
    @Test(
        "a final 4xx is rejected with its reason and nothing is queued or re-sent",
        arguments: [
            Wire.refusal(400, "empty_reflection", "Reflection must be at least 20 characters."),
            Wire.refusal(403, "chapter_locked", "This chapter is locked."),
            Wire.refusal(400, "invalid_example_id", "exampleId not found in chapter."),
            Wire.refusal(403, "account_deleted", "This account has been deleted and is no longer accessible."),
        ]
    )
    func rejectedSaveIsFinalShowsReasonKeepsDraftNotQueued(_ refusal: SocialHTTPAnswer) async throws {
        let namespace = freshStorageNamespace()
        defer { try? FileManager.default.removeItem(at: Wire.accountDirectory(namespace)) }
        let (repo, host) = try SocialHTTPStub.liveRepository([Wire.post: refusal], storageNamespace: namespace)

        let outcome = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: Wire.text
        )
        guard case .rejected(let rejection) = outcome else {
            Issue.record("expected rejected, got \(outcome)")
            return
        }
        #expect(!rejection.message.isEmpty)
        if refusal.body.range(of: Data("empty_reflection".utf8)) != nil {
            #expect(rejection.code == "empty_reflection")
            #expect(rejection.message == "Reflection must be at least 20 characters.")
        }
        #expect(await pendingStates(repo).isEmpty)

        _ = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(posts(host).count == 1)
    }

    @Test("a 5xx or no network keeps the item pending; each load retries it once, with its example")
    func failedSaveStaysPendingAndRetriesOncePerLoad() async throws {
        let namespace = freshStorageNamespace()
        defer { try? FileManager.default.removeItem(at: Wire.accountDirectory(namespace)) }
        let serverError = Wire.refusal(500, "server_error", "An unexpected server error occurred.")
        let (repo, host) = try SocialHTTPStub.liveRepository([Wire.post: serverError], storageNamespace: namespace)

        let outcome = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: Wire.text
        )
        guard case .pending(let item) = outcome else {
            Issue.record("expected pending, got \(outcome)")
            return
        }
        #expect(item.exampleId == Wire.exampleId)
        #expect(await pendingStates(repo) == [.pending])

        SocialHTTPStub.setAnswer(.offline, for: Wire.post, host: host)
        _ = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(posts(host).count == 2)
        #expect(await pendingStates(repo) == [.pending])

        SocialHTTPStub.setAnswer(Wire.w1Post2xx(Wire.text), for: Wire.post, host: host)
        let after = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(after.isEmpty)
        #expect(posts(host).count == 3)
        #expect(posts(host).allSatisfy { $0.jsonBody?["exampleId"] as? String == Wire.exampleId })
    }

    @Test("a queued item refused on retry is kept, marked rejected with its reason, and never re-sent")
    func queuedItemRefusedOnRetryIsKeptAsRejected() async throws {
        let namespace = freshStorageNamespace()
        defer { try? FileManager.default.removeItem(at: Wire.accountDirectory(namespace)) }
        let (repo, host) = try SocialHTTPStub.liveRepository([Wire.post: .offline], storageNamespace: namespace)
        _ = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: Wire.text
        )

        SocialHTTPStub.setAnswer(Wire.refusal(403, "chapter_locked", "This chapter is locked."), for: Wire.post, host: host)
        let after = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        let kept = try #require(after.first)
        #expect(after.count == 1)
        #expect(kept.syncState == .rejected)
        #expect(kept.text == Wire.text)
        #expect(kept.rejection != nil)

        _ = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(posts(host).count == 2)
    }

    /// Target G (the outbox half). The fixture is the BASE format: captured by
    /// encoding the base `PendingReflectionItem` exactly as
    /// `ReflectionOutbox.persist` does, at fcb766b, before this change
    /// (~/cf-wt/_scratch/W2-SOCIAL-SURFACES/red/impl-s3-base-outbox-capture.log).
    @Test("a pending item written before exampleId existed is never sent and never dropped")
    func pendingItemWithoutExampleIdIsNeverSentOrDropped() async throws {
        let baseOutbox = """
        [{"syncState":"pending","createdAt":"2026-09-21T14:13:20Z","localId":"legacy-1","feedbackState":"none",\
        "chapterN":3,"bookId":"atomic-habits","text":"I stack the cue onto brushing my teeth every night."},\
        {"chapterN":3,"syncState":"pending","feedbackState":"pending",\
        "text":"Written offline before exampleId existed, asked for feedback.","localId":"legacy-2",\
        "createdAt":"2026-09-21T14:15:00Z","bookId":"atomic-habits"}]
        """
        let namespace = freshStorageNamespace()
        let directory = try Wire.accountDirectory(namespace)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(baseOutbox.utf8).write(to: directory.appending(path: "pending_reflections.json"))

        let (repo, host) = try SocialHTTPStub.liveRepository(
            [Wire.post: Wire.w1Post2xx(Wire.text), Wire.get: Wire.w1Get([("ex-other", "Another example's reflection text.")])],
            storageNamespace: namespace
        )
        let legacy = await repo.getPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(legacy.map(\.localId) == ["legacy-1", "legacy-2"])
        #expect(legacy.allSatisfy { $0.exampleId == nil && $0.syncState == .pending })
        #expect(legacy.map(\.text) == [
            "I stack the cue onto brushing my teeth every night.",
            "Written offline before exampleId existed, asked for feedback.",
        ])

        // A load: retry, then read the history. Nothing id-less is sent, and no feedback is asked for.
        let afterSync = try await repo.syncPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        _ = try await repo.getReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        #expect(posts(host).isEmpty)
        #expect(afterSync == legacy)

        // A new save for an example leaves them alone.
        _ = try await repo.postReflection(
            bookId: Wire.bookId, chapterN: Wire.chapterN, exampleId: Wire.exampleId, text: Wire.text
        )
        #expect(await repo.getPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN) == legacy)

        // And they survive a relaunch.
        let (relaunched, _) = try SocialHTTPStub.liveRepository([:], storageNamespace: namespace)
        #expect(await relaunched.getPendingReflections(bookId: Wire.bookId, chapterN: Wire.chapterN) == legacy)
    }

    /// The CL-065 client half: a failed history read throws, never returns `[]`.
    @Test(
        "a history read fails loudly on the deployed 405, a 5xx, an unreadable body or no network",
        arguments: [
            Wire.deployedGet405,
            Wire.refusal(500, "server_error", "An unexpected server error occurred."),
            SocialHTTPAnswer(200, "{}"),
            SocialHTTPAnswer.offline,
        ]
    )
    func historyReadFailuresThrowNeverEmpty(_ answer: SocialHTTPAnswer) async throws {
        let namespace = freshStorageNamespace()
        defer { try? FileManager.default.removeItem(at: Wire.accountDirectory(namespace)) }
        let (repo, host) = try SocialHTTPStub.liveRepository([Wire.get: answer], storageNamespace: namespace)
        await #expect(throws: (any Error).self) {
            _ = try await repo.getReflections(bookId: Wire.bookId, chapterN: Wire.chapterN)
        }
        #expect(SocialHTTPStub.requests(host: host).map(\.method) == ["GET"])

        SocialHTTPStub.setAnswer(Wire.w1Get([]), for: Wire.get, host: host)
        #expect(try await repo.getReflections(bookId: Wire.bookId, chapterN: Wire.chapterN).isEmpty)
    }
}
