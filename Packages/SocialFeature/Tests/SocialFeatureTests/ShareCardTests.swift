import Foundation
import Synchronization
import Testing
@testable import SocialFeature
import Models
import CoreKit
import Networking

// MARK: - ShareCardType tests

@Suite("ShareCardType")
struct ShareCardTypeTests {
    @Test("Known raw values decode correctly")
    func knownRawValues() {
        #expect(ShareCardType(rawValue: "chapter") == .chapter)
        #expect(ShareCardType(rawValue: "badge")   == .badge)
        #expect(ShareCardType(rawValue: "streak")  == .streak)
        #expect(ShareCardType(rawValue: "book")    == .book)
    }

    @Test("Case-insensitive decoding")
    func caseInsensitive() {
        #expect(ShareCardType(rawValue: "CHAPTER") == .chapter)
        #expect(ShareCardType(rawValue: "Streak")  == .streak)
    }

    @Test("Unknown raw values produce .unknown — never crash")
    func unknownRawValue() {
        let type = ShareCardType(rawValue: "future_type_v99")
        if case .unknown(let raw) = type {
            #expect(raw == "future_type_v99")
        } else {
            Issue.record("Expected .unknown case")
        }
    }

    @Test("rawValue round-trips for all known cases")
    func roundTrip() {
        let cases: [ShareCardType] = [.chapter, .badge, .streak, .book]
        for cardType in cases {
            #expect(ShareCardType(rawValue: cardType.rawValue) == cardType)
        }
    }

    @Test("Codable encode/decode round-trips")
    func codable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for cardType in [ShareCardType.chapter, .badge, .streak, .book] {
            let data = try encoder.encode(cardType)
            let decoded = try decoder.decode(ShareCardType.self, from: data)
            #expect(decoded == cardType)
        }
    }

    @Test("Unknown Codable value decodes to .unknown — never throws")
    func unknownCodable() throws {
        let data = try JSONEncoder().encode("completely_new_type")
        let decoded = try JSONDecoder().decode(ShareCardType.self, from: data)
        if case .unknown(let raw) = decoded {
            #expect(raw == "completely_new_type")
        } else {
            Issue.record("Expected .unknown case")
        }
    }
}

// MARK: - ShareEventDestination tests

/// The deployed route accepts exactly these four (`me/share-events/route.ts:19`,
/// `VALID_DESTINATIONS = clipboard|twitter|linkedin|download`); anything else is
/// a 400 `invalid_destination` (`:39-41`).
@Suite("ShareEventDestination")
struct ShareEventDestinationTests {
    @Test("the destinations are exactly the four the route accepts")
    func destinationsAreTheRoutesFour() {
        #expect(Set(ShareEventDestination.allCases.map(\.rawValue))
            == ["clipboard", "twitter", "linkedin", "download"])
    }
}

// MARK: - ShareEventBody tests

@Suite("ShareEventBody")
struct ShareEventBodyTests {
    @Test("Encodes cardType and destination raw values")
    func encodesRawValues() throws {
        let body = ShareEventBody(cardType: .streak, destination: .clipboard)
        let data = try JSONEncoder().encode(body)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: String]
        #expect(json?["cardType"] == "streak")
        #expect(json?["destination"] == "clipboard")
    }
}

// MARK: - Share event: posted once, after a completed share (W1 invariant 19)

/// `UIActivity.ActivityType` raw values, spelled out because this suite runs on
/// the macOS host, where UIKit's constants do not exist. Their UIKit spellings
/// are `.copyToPasteboard`, `.postToTwitter`, `.saveToCameraRoll`, and LinkedIn's
/// share extension bundle identifier.
private enum Activity {
    static let copy = "com.apple.UIKit.activity.CopyToPasteboard"
    static let twitter = "com.apple.UIKit.activity.PostToTwitter"
    static let cameraRoll = "com.apple.UIKit.activity.SaveToCameraRoll"
    static let linkedIn = "com.linkedin.LinkedIn.ShareExtension"
    static let messages = "com.apple.UIKit.activity.Message"
    static let airDrop = "com.apple.UIKit.activity.AirDrop"
    static let mail = "com.apple.UIKit.activity.Mail"
    static let facebook = "com.apple.UIKit.activity.PostToFacebook"
}

struct ShareOutcomeCase: Sendable, CustomTestStringConvertible {
    let activityType: String?
    let completed: Bool
    let expected: ShareEventDestination?

    var testDescription: String { "\(activityType ?? "nil") completed=\(completed)" }
}

private let shareOutcomeCases: [ShareOutcomeCase] = [
    .init(activityType: Activity.copy, completed: true, expected: .clipboard),
    .init(activityType: Activity.twitter, completed: true, expected: .twitter),
    .init(activityType: Activity.cameraRoll, completed: true, expected: .download),
    .init(activityType: Activity.linkedIn, completed: true, expected: .linkedin),
    // Cancelled: nothing was shared.
    .init(activityType: Activity.copy, completed: false, expected: nil),
    .init(activityType: Activity.twitter, completed: false, expected: nil),
    .init(activityType: Activity.cameraRoll, completed: false, expected: nil),
    .init(activityType: Activity.linkedIn, completed: false, expected: nil),
    .init(activityType: nil, completed: false, expected: nil),
    // Shared, but somewhere the route has no destination for.
    .init(activityType: nil, completed: true, expected: nil),
    .init(activityType: Activity.messages, completed: true, expected: nil),
    .init(activityType: Activity.airDrop, completed: true, expected: nil),
    .init(activityType: Activity.mail, completed: true, expected: nil),
    .init(activityType: Activity.facebook, completed: true, expected: nil),
    .init(activityType: "com.example.unknown.ShareExtension", completed: true, expected: nil),
]

/// Counts what the model reports to analytics. `Mutex`, not a lock-guarded
/// var, so the spy is `Sendable` without a hatch.
private final class AnalyticsSpy: AnalyticsClient {
    private let events = Mutex<[String]>([])
    func track(_ event: AnalyticsEvent) { events.withLock { $0.append(event.name) } }
    func beacon(_ name: String, properties: [String: String]) {}
    func flush() async {}
    var tracked: [String] { events.withLock { $0 } }
}

@Suite("W1 share event after a completed share")
@MainActor
struct ShareEventOutcomeTests {
    private static let input = ShareCardInput.streak(days: 7, userName: nil, tier: .reader)

    private func model(_ repo: FakeSocialRepository, analytics: AnalyticsSpy = AnalyticsSpy()) -> ShareCardModel {
        ShareCardModel(input: Self.input, repository: repo, analytics: analytics, render: { "rendered-card" })
    }

    // S [CR1-contract-decode-exhaustive-18]
    @Test("posts once, only after a completed share, with a destination the route accepts",
          arguments: shareOutcomeCases)
    func shareEventPostsOnlyAfterCompletedShareWithAcceptedDestination(_ row: ShareOutcomeCase) async throws {
        let repo = FakeSocialRepository()
        let analytics = AnalyticsSpy()
        let model = model(repo, analytics: analytics)

        await model.prepareAndShare()
        #expect(model.phase == .ready)
        #expect(await repo.recordedShareEvents.isEmpty, "a share event was posted before the reader shared")
        #expect(analytics.tracked.isEmpty, "a share was tracked before the reader shared")

        await model.shareSheetDidFinish(activityType: row.activityType, completed: row.completed)

        let events = await repo.recordedShareEvents
        if let expected = row.expected {
            #expect(events.count == 1)
            #expect(events.first?.0 == .streak)
            #expect(events.first?.1 == expected)
        } else {
            #expect(events.isEmpty, "posted \(events.map { $0.1.rawValue }) for \(row.testDescription)")
        }
        #expect(analytics.tracked.count == (row.completed ? 1 : 0))

        // One share, one event: a second answer for the same share adds nothing.
        await model.shareSheetDidFinish(activityType: Activity.copy, completed: true)
        let after = await repo.recordedShareEvents
        if row.completed {
            #expect(after.count == events.count, "one share posted twice")
            #expect(analytics.tracked.count == 1)
        }
    }

    @Test("an answer with no rendered card behind it posts nothing")
    func noShareNoEvent() async {
        let repo = FakeSocialRepository()
        let model = model(repo)
        await model.shareSheetDidFinish(activityType: Activity.copy, completed: true)
        #expect(await repo.recordedShareEvents.isEmpty)
    }

    @Test("a second share of the card posts its own event")
    func eachShareReportsOnce() async {
        let repo = FakeSocialRepository()
        let model = model(repo)
        await model.prepareAndShare()
        await model.shareSheetDidFinish(activityType: Activity.copy, completed: true)
        model.reset()
        await model.prepareAndShare()
        await model.shareSheetDidFinish(activityType: Activity.cameraRoll, completed: true)
        #expect(await repo.recordedShareEvents.map { $0.1 } == [.clipboard, .download])
    }

    @Test("the wire body carries cardType and destination only, never a referral code")
    func wireBodyHasNoReferralCode() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(Data(#"{"ok":true,"shareId":"3f2a"}"#.utf8)), for: "/book/me/share-events")
        let repo = try DeployedPairFixtures.accepterRepository(client)
        let model = ShareCardModel(input: Self.input, repository: repo, render: { "rendered-card" })

        await model.prepareAndShare()
        #expect(await client.recordedEndpoints.isEmpty)
        await model.shareSheetDidFinish(activityType: Activity.linkedIn, completed: true)

        let sent = await client.recordedEndpoints
        #expect(sent.count == 1)
        let endpoint = try #require(sent.first)
        #expect(endpoint.method == .post)
        #expect(endpoint.path == "/book/me/share-events")
        let body = try #require(endpoint.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(json.keys) == ["cardType", "destination"])
        #expect(json["cardType"] as? String == "streak")
        #expect(json["destination"] as? String == "linkedin")
    }
}

// MARK: - ShareCardInput tests

@Suite("ShareCardInput")
struct ShareCardInputTests {
    @Test("cardType returns correct type for each variant")
    func cardTypeMapping() {
        let chapter = ShareCardInput.chapter(
            bookTitle: "Test", bookEmoji: "📚",
            chapterNumber: 1, chapterTitle: "Intro",
            userName: nil, tier: .reader
        )
        let badge = ShareCardInput.badge(
            badgeName: "Badge", badgeDescription: "",
            badgeIcon: nil, category: "reading",
            userName: nil, tier: .reader
        )
        let streak = ShareCardInput.streak(
            days: 7, userName: nil, tier: .reader
        )
        let book = ShareCardInput.book(
            bookTitle: "Book", bookEmoji: "📖",
            authorName: nil, totalChapters: 5,
            userName: nil, tier: .reader
        )

        #expect(chapter.cardType == .chapter)
        #expect(badge.cardType == .badge)
        #expect(streak.cardType == .streak)
        #expect(book.cardType == .book)
    }
}

// MARK: - FakeSocialRepository share event recording

@Suite("FakeSocialRepository — share events")
struct FakeShareEventTests {
    @Test("Records share events in order")
    func recordsEvents() async throws {
        let repo = FakeSocialRepository()
        try await repo.postShareEvent(cardType: .chapter, destination: .twitter)
        try await repo.postShareEvent(cardType: .streak, destination: .download)

        let events = await repo.recordedShareEvents
        #expect(events.count == 2)
        #expect(events[0].0 == .chapter)
        #expect(events[0].1 == .twitter)
        #expect(events[1].0 == .streak)
        #expect(events[1].1 == .download)
    }

    @Test("Throws when forced error is set")
    func throwsOnForcedError() async {
        let repo = FakeSocialRepository(error: .offline)
        do {
            try await repo.postShareEvent(cardType: .badge, destination: .clipboard)
            Issue.record("Expected an error to be thrown")
        } catch let error as AppError {
            if case .offline = error { /* expected */ } else {
                Issue.record("Expected .offline, got \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}
