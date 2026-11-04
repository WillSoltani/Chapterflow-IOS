import Foundation
import Testing
@testable import Models

// CR2-persistence-schema-and-data-actors-05 (invariants 32-35) and H4, H6 (invariant 46).
//
// A load-bearing field that goes missing or arrives mistyped either fails the
// decode (when every deployed response path sends it) or decodes as `nil` that a
// screen renders as unknown — never a plausible 0, `[]` or `""`. The full
// classification of the inventory is in the W5-SYNC-RESILIENCE report; the rows
// below are the sites this package changed.

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder.chapterFlow.decode(T.self, from: Data(json.utf8))
}

/// W2-BE-READING-DAY's `dashboard.get` body, copied from the owning branch
/// (backend `f6c776d`, `_contracts/native-contract-registry.ts:3400-3420, :3770-3792`;
/// route `me/dashboard/route.ts:155-184`), with `extra` spliced into the object.
private func zoneBucketedBody(today: String = #""todayReadingMinutes":12"#, zone: String = #""readingDayTimezone":"America/Toronto""#) -> String {
    """
    {"catalog":[],"entitlement":{"plan":"FREE"},"profile":null,"settings":{"privacy":{"saveReadingHistory":true}},\
    "progress":[],"bookStates":[],"chapterStates":[],"saved":[],"readingDays":[\
    {"userId":"user-synthetic","dayKey":"2026-09-26","totalActiveMs":720000,"updatedAt":"2026-09-27T02:30:00.000Z",\
    "lastActivityAt":"2026-09-27T02:30:00.000Z","timezone":"America/Toronto"}],"badgeAwards":[],"insightPointsBalance":140,\
    \(zone),"readingDayToday":"2026-09-26",\(today),"partial":false,"warnings":[]}
    """
}

/// The deployed aggregate before the W8 deploy (`ef6f6a7ee`, `me/dashboard/route.ts:131-148`):
/// none of the reading-day fields.
private let predeployBody = """
{"catalog":[],"entitlement":{"plan":"FREE"},"profile":null,"settings":{"privacy":{"saveReadingHistory":true}},\
"progress":[],"bookStates":[],"chapterStates":[],"saved":[],"readingDays":[],"badgeAwards":[],"insightPointsBalance":140,\
"partial":false,"warnings":[]}
"""

@Suite("Reading-day decode (H6)")
struct ReadingDayDecodeTests {

    @Test("todayReadingMinutes: a number is confirmed, null is unknown, absent is 'not zone-bucketed yet'")
    func todayMinutesNullIsUnknownAndAbsentIsNotZoneBucketed() throws {
        let confirmed = try decode(DashboardResponse.self, zoneBucketedBody()).dashboard
        #expect(confirmed.todayReadingMinutes == 12)
        #expect(confirmed.readingDayTimezone == "America/Toronto")
        #expect(confirmed.readingDayToday == "2026-09-26")
        #expect(confirmed.isZoneBucketed)

        let unknown = try decode(DashboardResponse.self, zoneBucketedBody(today: #""todayReadingMinutes":null"#)).dashboard
        #expect(unknown.todayReadingMinutes == nil)
        // Null minutes never make a body look pre-deploy: the zone says it is bucketed.
        #expect(unknown.isZoneBucketed)

        let predeploy = try decode(DashboardResponse.self, predeployBody).dashboard
        #expect(predeploy.todayReadingMinutes == nil)
        #expect(predeploy.readingDayTimezone == nil)
        #expect(predeploy.readingDayToday == nil)
        #expect(!predeploy.isZoneBucketed)
    }

    @Test("the account's disk cache keeps the reader-day fields")
    func cachedDashboardRoundTrips() throws {
        let dashboard = try decode(DashboardResponse.self, zoneBucketedBody()).dashboard
        let cached = try JSONEncoder().encode(DashboardResponse(dashboard: dashboard))
        let restored = try JSONDecoder.chapterFlow.decode(DashboardResponse.self, from: cached).dashboard
        #expect(restored.todayReadingMinutes == 12)
        #expect(restored.readingDayTimezone == "America/Toronto")
        #expect(restored.readingDayToday == "2026-09-26")
    }
}

/// One classified load-bearing field this package changed: a deployed-shape body
/// with the field removed, and one with it mistyped.
struct LoadBearingRow: Sendable, CustomTestStringConvertible {
    let field: String
    let missing: String
    let mistyped: String
    /// `nil` when the decode failed; otherwise the decoded field rendered for
    /// comparison, where `"nil"` is unknown.
    let read: @Sendable (String) -> String?

    var testDescription: String { field }
}

@Suite("Load-bearing decode (CR2-…-05)")
struct LoadBearingDecodeTests {

    static let rows: [LoadBearingRow] = [
        LoadBearingRow(
            field: "Dashboard.todayReadingMinutes",
            missing: zoneBucketedBody(today: #""unrelated":1"#),
            mistyped: zoneBucketedBody(today: #""todayReadingMinutes":"12""#),
            read: { json in
                (try? decode(DashboardResponse.self, json)).map { String(describing: $0.dashboard.todayReadingMinutes) }
            }
        ),
        LoadBearingRow(
            field: "Dashboard.readingDayTimezone",
            missing: zoneBucketedBody(zone: #""unrelated":1"#),
            mistyped: zoneBucketedBody(zone: #""readingDayTimezone":42"#),
            read: { json in
                (try? decode(DashboardResponse.self, json)).map { String(describing: $0.dashboard.readingDayTimezone) }
            }
        ),
        LoadBearingRow(
            field: "ProgressOverviewResponse.books",
            missing: #"{"summary":{"booksStarted":1}}"#,
            mistyped: #"{"summary":{"booksStarted":1},"books":"none"}"#,
            read: { json in
                (try? decode(ProgressOverviewResponse.self, json)).map { String($0.progress.count) }
            }
        ),
    ]

    @Test("a missing or mistyped load-bearing field fails the decode or reads as unknown, never 0, [] or \"\"", arguments: rows)
    func missingOrMistypedFieldIsNeverAPlausibleValue(row: LoadBearingRow) {
        for json in [row.missing, row.mistyped] {
            let read = row.read(json)
            #expect(read == nil || read == "nil", "\(row.field) read as \(read ?? "a failed decode")")
        }
    }

    @Test("ProgressOverviewResponse with neither progress nor books does not decode as []")
    func progressOverviewWithNeitherKeyIsNotEmpty() {
        #expect(throws: DecodingError.self) {
            try decode(ProgressOverviewResponse.self, #"{"summary":{"booksStarted":0}}"#)
        }
        // The deployed shape with no books is a real empty list.
        #expect((try? decode(ProgressOverviewResponse.self, #"{"summary":{},"books":[]}"#))?.progress.isEmpty == true)
    }
}
