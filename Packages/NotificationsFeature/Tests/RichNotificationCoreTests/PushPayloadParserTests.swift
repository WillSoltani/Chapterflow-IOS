import Testing
import Foundation
@testable import RichNotificationCore

@Suite("PushPayloadParser")
struct PushPayloadParserTests {

    // MARK: - typeRaw

    @Test("typeRaw is extracted from 'type' key")
    func typeRawExtracted() {
        let payload = PushPayloadParser.parse(["type": "badge_earned"])
        #expect(payload.typeRaw == "badge_earned")
    }

    @Test("missing type key yields empty string, not crash (RF2)")
    func missingTypeYieldsEmptyString() {
        let payload = PushPayloadParser.parse([:])
        #expect(payload.typeRaw == "")
    }

    // MARK: - imageURL

    @Test("HTTPS imageURL is accepted")
    func httpsImageURLAccepted() {
        let payload = PushPayloadParser.parse(["imageURL": "https://cdn.example.com/badge.png"])
        #expect(payload.imageURL?.absoluteString == "https://cdn.example.com/badge.png")
    }

    @Test("HTTP imageURL is rejected for security")
    func httpImageURLRejected() {
        let payload = PushPayloadParser.parse(["imageURL": "http://cdn.example.com/badge.png"])
        #expect(payload.imageURL == nil)
    }

    @Test("image_url snake_case key is accepted")
    func snakeCaseImageURLKey() {
        let payload = PushPayloadParser.parse(["image_url": "https://cdn.example.com/img.jpg"])
        #expect(payload.imageURL != nil)
    }

    @Test("invalid URL string yields nil imageURL without crash")
    func invalidImageURLYieldsNil() {
        let payload = PushPayloadParser.parse(["imageURL": "not a url !!"])
        #expect(payload.imageURL == nil)
    }

    @Test("empty imageURL string yields nil")
    func emptyImageURLYieldsNil() {
        let payload = PushPayloadParser.parse(["imageURL": ""])
        #expect(payload.imageURL == nil)
    }

    // MARK: - deepLink

    @Test("chapterflow:// deepLink is accepted")
    func chapterflowDeepLinkAccepted() {
        let payload = PushPayloadParser.parse(["deepLink": "chapterflow://engagement"])
        #expect(payload.deepLink?.absoluteString == "chapterflow://engagement")
    }

    @Test("https deepLink is rejected — wrong scheme")
    func httpsDeepLinkRejected() {
        let payload = PushPayloadParser.parse(["deepLink": "https://example.com"])
        #expect(payload.deepLink == nil)
    }

    @Test("deep_link snake_case key is accepted")
    func snakeCaseDeepLink() {
        let payload = PushPayloadParser.parse(["deep_link": "chapterflow://review"])
        #expect(payload.deepLink?.absoluteString == "chapterflow://review")
    }

    // MARK: - chapterNumber

    @Test("chapterNumber as Int is parsed")
    func chapterNumberAsInt() {
        let payload = PushPayloadParser.parse(["chapterNumber": 7])
        #expect(payload.chapterNumber == 7)
    }

    @Test("chapterNumber as String is parsed")
    func chapterNumberAsString() {
        let payload = PushPayloadParser.parse(["chapterNumber": "12"])
        #expect(payload.chapterNumber == 12)
    }

    @Test("chapter_number snake_case key is parsed")
    func snakeCaseChapterNumber() {
        let payload = PushPayloadParser.parse(["chapter_number": 3])
        #expect(payload.chapterNumber == 3)
    }

    @Test("missing chapterNumber yields nil without crash")
    func missingChapterNumber() {
        let payload = PushPayloadParser.parse([:])
        #expect(payload.chapterNumber == nil)
    }

    @Test("non-numeric chapterNumber string yields nil")
    func nonNumericChapterNumber() {
        let payload = PushPayloadParser.parse(["chapterNumber": "abc"])
        #expect(payload.chapterNumber == nil)
    }

    // MARK: - badgeKey + badgeName

    @Test("badgeKey is extracted")
    func badgeKeyExtracted() {
        let payload = PushPayloadParser.parse(["badgeKey": "first_chapter"])
        #expect(payload.badgeKey == "first_chapter")
    }

    @Test("badge_key snake_case is accepted")
    func badgeKeySnakeCase() {
        let payload = PushPayloadParser.parse(["badge_key": "week_streak"])
        #expect(payload.badgeKey == "week_streak")
    }

    @Test("badgeName is extracted")
    func badgeNameExtracted() {
        let payload = PushPayloadParser.parse(["badgeName": "First Chapter"])
        #expect(payload.badgeName == "First Chapter")
    }

    @Test("badge_name snake_case is accepted")
    func badgeNameSnakeCase() {
        let payload = PushPayloadParser.parse(["badge_name": "Week Streak"])
        #expect(payload.badgeName == "Week Streak")
    }

    // MARK: - Nested data block (CR2-third-party-extensions-policy-04)

    /// Raw shape of a deployed `badge_earned` push: `buildApnsPayload`
    /// (`push-payload-core.ts:321-339`) puts `routeSpecFor`'s `data`
    /// (`{achievementId, badgeId, ip}`, `:128-135`) under a nested `"data"` key.
    @Test("reads badgeId from the nested data block")
    func nestedBadgeId() {
        let payload = PushPayloadParser.parse([
            "aps": [
                "alert": ["title": "Badge earned", "body": "First chapter"],
                "sound": "default", "category": "ACHIEVEMENT", "thread-id": "achievements",
                "badge": 3, "mutable-content": 1,
            ] as [String: Any],
            "type": "badge_earned",
            "route": "chapterflow://progress/achievements",
            "data": ["achievementId": "a1", "badgeId": "first_chapter", "ip": 10] as [String: Any],
        ])
        #expect(payload.badgeId == "first_chapter")
        #expect(payload.achievementId == "a1")
    }

    @Test("a push without a data block, or without the ids, reads them as absent")
    func nestedIdsAbsent() {
        #expect(PushPayloadParser.parse(["type": "badge_earned"]).badgeId == nil)
        // A journey badge carries journeyId and no badgeId (push-payload-core.ts:107-115).
        let journey = PushPayloadParser.parse(["type": "badge_earned", "data": ["journeyId": "j1", "ip": 10]])
        #expect(journey.badgeId == nil)
        #expect(journey.achievementId == nil)
        // RF2: a malformed data value never crashes.
        #expect(PushPayloadParser.parse(["data": "not-a-dictionary"]).badgeId == nil)
        // The id is read only from the nested block the server sends.
        #expect(PushPayloadParser.parse(["badgeId": "top_level"]).badgeId == nil)
    }

    // MARK: - bookId

    @Test("bookId is extracted")
    func bookIdExtracted() {
        let payload = PushPayloadParser.parse(["bookId": "abc-123"])
        #expect(payload.bookId == "abc-123")
    }

    @Test("book_id snake_case is accepted")
    func bookIdSnakeCase() {
        let payload = PushPayloadParser.parse(["book_id": "xyz-789"])
        #expect(payload.bookId == "xyz-789")
    }

    // MARK: - RF2 safety

    @Test("RF2: completely empty payload never crashes")
    func emptyPayloadSafe() {
        let payload = PushPayloadParser.parse([:])
        #expect(payload.typeRaw == "")
        #expect(payload.imageURL == nil)
        #expect(payload.badgeKey == nil)
        #expect(payload.badgeName == nil)
        #expect(payload.bookId == nil)
        #expect(payload.chapterNumber == nil)
        #expect(payload.deepLink == nil)
    }

    @Test("RF2: unexpected extra keys do not crash")
    func extraKeysSafe() {
        let payload = PushPayloadParser.parse([
            "type": "badge_earned",
            "future_key_2027": "some_value",
            "nested_data": ["key": "value"]
        ])
        #expect(payload.typeRaw == "badge_earned")
    }

    @Test("RF2: unknown type value parses without crash")
    func unknownTypeSafe() {
        let payload = PushPayloadParser.parse(["type": "a_brand_new_server_type_2026"])
        #expect(payload.typeRaw == "a_brand_new_server_type_2026")
    }
}

/// What the `ACHIEVEMENT` content extension draws (invariant 22): only fields
/// the push carries, and a missing field falls back to the alert text.
@Suite("BadgeCelebrationContent")
struct BadgeCelebrationContentTests {

    // buildApnsPayload, push-payload-core.ts:321-339 (badge_earned, :128-135).
    private let badgePush: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "Badge earned", "body": "First chapter"], "category": "ACHIEVEMENT"],
        "type": "badge_earned",
        "data": ["achievementId": "a1", "badgeId": "first_chapter", "ip": 10],
    ]

    @Test("a badge push draws its alert text and the symbol for its badge family")
    func drawsWhatThePushCarries() {
        let content = BadgeCelebrationContent(alertTitle: "Badge earned", alertBody: "First chapter", userInfo: badgePush)
        #expect(content.title == "Badge earned")
        #expect(content.body == "First chapter")
        #expect(content.badgeSymbol == "book.fill")
        for (badgeId, symbol) in [("streak_7", "flame.fill"), ("quiz_master", "checkmark.seal.fill"),
                                  ("social_first", "person.2.fill"), ("journey_complete", "trophy.fill")] {
            let push: [AnyHashable: Any] = ["type": "badge_earned", "data": ["badgeId": badgeId]]
            #expect(BadgeCelebrationContent(alertTitle: "t", alertBody: "b", userInfo: push).badgeSymbol == symbol)
        }
    }

    @Test("a missing field falls back to the alert text, never to a placeholder or an empty badge")
    func missingFieldsFallBack() {
        // No data block (and a top-level badgeId the server never sends): no badge.
        let noBadge = BadgeCelebrationContent(
            alertTitle: "Journey complete", alertBody: "You finished Habits 101",
            userInfo: ["type": "badge_earned", "badgeId": "first_chapter"]
        )
        #expect(noBadge.badgeSymbol == nil)
        #expect(noBadge.title == "Journey complete")

        // An empty alert line is not drawn at all.
        let noBody = BadgeCelebrationContent(alertTitle: "Badge earned", alertBody: "", userInfo: badgePush)
        #expect(noBody.body == nil)
        #expect(noBody.title == "Badge earned")
        let noTitle = BadgeCelebrationContent(alertTitle: "", alertBody: "First chapter", userInfo: [:])
        #expect(noTitle.title == nil)
        #expect(noTitle.body == "First chapter")
        #expect(noTitle.badgeSymbol == nil)
    }
}
