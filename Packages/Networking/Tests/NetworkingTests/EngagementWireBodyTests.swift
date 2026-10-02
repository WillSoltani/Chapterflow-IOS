import Foundation
import Testing
@testable import Networking

// W2-SURFACES — the engagement write bodies must be exactly what the DEPLOYED
// routes read (backend ef6f6a7ee):
//  - app/app/api/book/me/shop/route.ts:97-107 — POST reads ONLY body.itemId
//    (requireString, maxLength 100); 200 → {itemId, balance, message} (:216-220).
//  - app/app/api/book/me/flow-points/redeem/route.ts:51-54 — POST reads ONLY
//    body.rewardId (requireString 3–64). There is no `action` and no equip route.

private func bodyObject(_ endpoint: Endpoint) throws -> [String: Any] {
    let data = try #require(endpoint.httpBody)
    let object = try JSONSerialization.jsonObject(with: data)
    return try #require(object as? [String: Any])
}

@Suite("Engagement wire bodies (ef6f6a7ee)")
struct EngagementWireBodyTests {

    @Test("a cosmetic purchase is POST /book/me/shop with body exactly {itemId}")
    func cosmeticPurchasePostsItemIdToShop() throws {
        let endpoint = try Endpoints.purchaseShopItem(itemId: "obsidian")
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/shop")
        #expect(endpoint.requiresAuth)
        let body = try bodyObject(endpoint)
        #expect(Set(body.keys) == ["itemId"])
        #expect(body["itemId"] as? String == "obsidian")
    }

    @Test("a reward redeem sends exactly {rewardId}: no itemId, no action")
    func rewardRedeemSendsOnlyRewardId() throws {
        let endpoint = try Endpoints.redeemFlowPoints(rewardId: "bonus_book_unlock")
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/flow-points/redeem")
        let body = try bodyObject(endpoint)
        #expect(Set(body.keys) == ["rewardId"])
        #expect(body["rewardId"] as? String == "bonus_book_unlock")
        #expect(body["action"] == nil)
        #expect(body["itemId"] == nil)
    }
}

// Commitments (backend ef6f6a7ee):
//  - me/commitments/route.ts:27-36 — POST reads bookId (trimmed, required),
//    chapterNumber (number ≥ 1, else 400 invalid_chapter), ifThenPlan (trimmed
//    10–500, else 400 invalid_plan) and followUpDays (7 → 7, anything else → 3).
//  - me/commitments/[commitmentId]/route.ts:33-60,137,169 — PATCH reads action
//    "complete" (followThroughReflection trimmed 10–1000, outcome?
//    helped|partly|didnt) or "skip"; anything else is 400 invalid_action.
//  - there is no GET /book/me/commitments/{id}: the route exports PATCH only.
// Scenarios: me/books/[bookId]/chapters/[chapterNumber]/scenarios/route.ts:148-441
// is not idempotent (daily slot + AI moderation per POST).
@Suite("Commitment and scenario wire bodies (ef6f6a7ee)")
struct CommitmentWireBodyTests {

    @Test("create sends exactly {bookId, chapterNumber, ifThenPlan, followUpDays}")
    func createCommitmentSendsChapterNumberIfThenPlanFollowUpDays() throws {
        let plan = CommitmentPlan(trigger: "I pour coffee", action: "I read one page").text
        let endpoint = try Endpoints.createCommitment(
            bookId: "b-atomic-habits", chapterNumber: 2, ifThenPlan: plan, followUpDays: 7
        )
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/commitments")
        let body = try bodyObject(endpoint)
        #expect(Set(body.keys) == ["bookId", "chapterNumber", "ifThenPlan", "followUpDays"])
        #expect(body["bookId"] as? String == "b-atomic-habits")
        #expect(body["chapterNumber"] as? Int == 2)
        #expect(body["ifThenPlan"] as? String == "If I pour coffee, then I read one page")
        #expect(body["followUpDays"] as? Int == 7)
        #expect(body["chapterId"] == nil && body["ifStatement"] == nil && body["thenStatement"] == nil)
    }

    @Test("the legacy create labels (SyncEngine drain) still send the deployed keys, by the same rule")
    func legacyCreateLabelsSendTheDeployedBody() throws {
        let endpoint = try Endpoints.createCommitment(
            bookId: "b-atomic-habits", chapterId: "b-atomic-habits-ch03",
            ifStatement: "I pour coffee", thenStatement: "I read one page", followUpDays: 3
        )
        let body = try bodyObject(endpoint)
        #expect(Set(body.keys) == ["bookId", "chapterNumber", "ifThenPlan", "followUpDays"])
        #expect(body["chapterNumber"] as? Int == 3)
        #expect(body["ifThenPlan"] as? String == "If I pour coffee, then I read one page")
        // An unreadable legacy chapter id is omitted (the server refuses it), never sent as 0.
        let unreadable = try bodyObject(Endpoints.createCommitment(
            bookId: "b", chapterId: "chapter-a", ifStatement: "I pour coffee",
            thenStatement: "I read one page", followUpDays: 3
        ))
        #expect(Set(unreadable.keys) == ["bookId", "ifThenPlan", "followUpDays"])
        #expect(unreadable["chapterNumber"] == nil)
    }

    @Test("create refuses what the route rejects instead of sending it")
    func createRefusesOutOfBoundsInput() {
        #expect(throws: (any Error).self) {
            try Endpoints.createCommitment(bookId: "b", chapterNumber: 0, ifThenPlan: "If a long enough plan", followUpDays: 3)
        }
        #expect(throws: (any Error).self) {
            try Endpoints.createCommitment(bookId: "b", chapterNumber: 1, ifThenPlan: "  short  ", followUpDays: 3)
        }
        #expect(throws: (any Error).self) {
            try Endpoints.createCommitment(
                bookId: "b", chapterNumber: 1, ifThenPlan: String(repeating: "x", count: 501), followUpDays: 3
            )
        }
        #expect(throws: (any Error).self) {
            try Endpoints.createCommitment(bookId: "b", chapterNumber: 1, ifThenPlan: "If a long enough plan", followUpDays: 5)
        }
        #expect(throws: (any Error).self) {
            try Endpoints.createCommitment(bookId: "  ", chapterNumber: 1, ifThenPlan: "If a long enough plan", followUpDays: 3)
        }
    }

    @Test("follow-up sends {action:complete, followThroughReflection, outcome?} or exactly {action:skip}")
    func followUpSendsActionCompleteAndFollowThroughReflection() throws {
        let complete = try Endpoints.updateCommitment(
            id: "c-1", reflection: "  It worked every single morning.  ", outcomeRawValue: "helped"
        )
        #expect(complete.method == .patch)
        #expect(complete.path == "/book/me/commitments/c-1")
        let body = try bodyObject(complete)
        #expect(Set(body.keys) == ["action", "followThroughReflection", "outcome"])
        #expect(body["action"] as? String == "complete")
        #expect(body["followThroughReflection"] as? String == "It worked every single morning.")
        #expect(body["outcome"] as? String == "helped")
        #expect(body["reflection"] == nil)

        let noOutcome = try bodyObject(Endpoints.updateCommitment(id: "c-1", reflection: "It worked most days."))
        #expect(Set(noOutcome.keys) == ["action", "followThroughReflection"])

        let skip = try bodyObject(Endpoints.updateCommitment(id: "c-1", action: .skip))
        #expect(Set(skip.keys) == ["action"])
        #expect(skip["action"] as? String == "skip")

        #expect(throws: (any Error).self) { try Endpoints.updateCommitment(id: "c-1", reflection: "too short") }
        #expect(throws: (any Error).self) {
            try Endpoints.updateCommitment(id: "c-1", reflection: String(repeating: "y", count: 1001))
        }
        #expect(throws: (any Error).self) {
            try Endpoints.updateCommitment(id: "c-1", reflection: "It worked most days.", outcomeRawValue: "great")
        }
    }

    @Test("the plan is composed by one rule and checked by the server's bounds, never truncated")
    func commitmentPlanComposesOneRuleAndRefusesOverLength() {
        #expect(CommitmentPlan(trigger: "  I pour coffee, ", action: " I read one page. ").text
                == "If I pour coffee, then I read one page.")
        #expect(CommitmentPlan(trigger: "If I pour coffee", action: "then I read one page").text
                == "If I pour coffee, then I read one page")
        #expect(CommitmentPlan(text: "If a, then b").check == .ok)
        #expect(CommitmentPlan(text: "  short  ").check == .tooShort(length: 5, minimum: 10))
        let long = CommitmentPlan(trigger: String(repeating: "x", count: 480), action: "read one page")
        #expect(long.check == .tooLong(length: long.text.utf16.count, maximum: 500))
        #expect(long.text.hasSuffix("then read one page")) // never truncated
        // UTF-16 code units, exactly as the server's `.length` counts them.
        #expect(CommitmentTextCheck("👍👍👍👍", bounds: 10...500) == .tooShort(length: 8, minimum: 10))
        #expect(CommitmentReflection(String(repeating: "y", count: 1001)).check == .tooLong(length: 1001, maximum: 1000))
    }

    @Test("a scenario submit is a POST that is never retried automatically")
    func scenarioSubmitIsNeverAutoRetried() throws {
        let endpoint = try Endpoints.postScenario(
            bookId: "b", chapterNumber: 1,
            body: ScenarioPostBody(title: "t", scenario: "s", whatToDo: "w", whyItMatters: "y", scope: "work")
        )
        #expect(endpoint.method == .post)
        #expect(endpoint.reliabilityPolicy.retryPolicy == .none)
    }
}
