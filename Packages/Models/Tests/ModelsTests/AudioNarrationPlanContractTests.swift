import Foundation
import Testing
@testable import Models

// W1-AUDIO-DOWNLOADS, targets A and B (CL-002, CL-019) — the `?mode=plan` body
// decoded from the bytes the DEPLOYED route sends.
//
// `Resources/audio_plan_deployed.json` is byte-copied from the package brief's
// success fixture (values synthetic, structure whitespace-free, as the route
// emits it). The shape is the deployed backend's, read at `ef6f6a7ee`:
//
//   app/app/api/book/books/[bookId]/chapters/[chapterNumber]/audio/route.ts:549
//     `return new NextResponse(JSON.stringify(result.plan), { status: 200, … })`
//     — the body IS the plan: there is no `{ plan: … }` envelope.
//   app/app/api/book/_lib/audio-narration-core.ts:537-561
//     `AudioPlanSegment { segmentId; type: PlanSegmentType; url; contentLength;
//      durationSeconds?; text?; rangeSupported: true }` and
//     `AudioPlan { version: 1; bookId; chapterNumber; tone; variant; expiresAt;
//      segments }` — the role is the wire key `type`, never `kind`.
//   app/app/api/book/_lib/audio-narration-core.ts:639-667
//     segment emission: `durationSeconds` only for the CBR types, `text` only
//     when a script is known, and the plan's four Now Playing fields
//     (`chapterTitle`, `bookTitle`, `coverEmoji`, `coverColor`) never sent.
//
// Every test decodes RAW BYTES. Encoding a client model and decoding it back
// (`MockAPIClient.setStub(<Encodable>)`) passes whatever the wire looks like.

@Suite("Audio narration plan — deployed contract")
struct AudioNarrationPlanContractTests {

    /// The ten roles `PlanSegmentType` declares (`audio-narration-core.ts:62-72`).
    static let documentedRoles: [(String, AudioSegmentKind)] = [
        ("userGreeting", .userGreeting),
        ("greeting", .greeting),
        ("bookIntro", .bookIntro),
        ("score", .score),
        ("chapterNumber", .chapterNumber),
        ("summary", .summary),
        ("transition", .transition),
        ("takeaways", .takeaways),
        ("recap", .recap),
        ("closing", .closing),
    ]

    static func deployedBytes() throws -> Data {
        let url = try #require(
            Bundle.module.url(
                forResource: "audio_plan_deployed", withExtension: "json", subdirectory: "Resources"
            ),
            "audio_plan_deployed.json is missing from the test bundle"
        )
        return try Data(contentsOf: url)
    }

    /// Both decoders a production consumer can reach: a plain `JSONDecoder`
    /// (no date strategy) and the shared ISO-8601 one. The plan must not depend
    /// on which one the transport happens to use.
    static let decoders: [JSONDecoder] = [JSONDecoder(), JSONDecoder.chapterFlow]

    // MARK: - A: the raw body is the plan

    @Test("the deployed raw plan body decodes, in server order, with every field")
    func decodesDeployedRawPlan() throws {
        let data = try Self.deployedBytes()
        for decoder in Self.decoders {
            let plan = try decoder.decode(AudioNarrationPlan.self, from: data)
            #expect(plan.version == 1)
            #expect(plan.bookId == "atomic-habits")
            #expect(plan.chapterNumber == 2)
            #expect(plan.tone == "direct")
            #expect(plan.variant == "medium")
            // 2026-09-26T18:00:00.000Z
            #expect(plan.expiresAt == Date(timeIntervalSince1970: 1_790_445_600))
            // Server order is narration order.
            #expect(plan.segments.map(\.segmentId) == [
                "greeting-user-evening", "book-intro", "chapter-number-2", "summary", "takeaways",
            ])
            #expect(plan.segments.map(\.kind) == [
                .userGreeting, .bookIntro, .chapterNumber, .summary, .takeaways,
            ])
            #expect(plan.segments.map(\.contentLength) == [40213, 90112, 30001, 2_400_000, 960_000])
            #expect(plan.segments.map(\.durationSeconds) == [2.5, nil, nil, 150, 60])
            #expect(plan.segments.map(\.text) == [
                "Good evening, Ada.", "Atomic Habits, by James Clear.", "Chapter two.", nil, nil,
            ])
            #expect(plan.segments.allSatisfy { $0.rangeSupported == true })
            #expect(plan.segments[3].url.path
                == "/book-content/audio/atomic-habits/2/direct/medium/summary.mp3")
            // The route never sends these; nothing may invent them.
            #expect(plan.chapterTitle == nil)
            #expect(plan.bookTitle == nil)
            #expect(plan.coverEmoji == nil)
            #expect(plan.coverColor == nil)
        }
    }

    @Test("a { plan } envelope still decodes to the same plan (fallback)")
    func envelopeFallbackDecodes() throws {
        let raw = try Self.deployedBytes()
        let rawText = try #require(String(data: raw, encoding: .utf8))
        let enveloped = Data("{\"plan\":\(rawText.trimmingCharacters(in: .whitespacesAndNewlines))}".utf8)
        for decoder in Self.decoders {
            let direct = try decoder.decode(AudioNarrationPlan.self, from: raw)
            let wrapped = try decoder.decode(AudioNarrationPlan.self, from: enveloped)
            #expect(wrapped == direct)
        }
    }

    // MARK: - B: the role is read from `type`

    @Test("the segment role reads the wire key `type` for all ten roles and unknowns")
    func segmentRoleReadsWireTypeKey() throws {
        for (raw, expected) in Self.documentedRoles {
            let json = """
            {"segmentId":"s","type":"\(raw)","url":"https://example.invalid/s.mp3","contentLength":1,"rangeSupported":true}
            """
            let segment = try JSONDecoder().decode(AudioSegment.self, from: Data(json.utf8))
            #expect(segment.kind == expected, "wire type \(raw)")
            // Recoverable, and never relabelled as a different known role.
            #expect(segment.kind.rawValue == raw)
            #expect(AudioSegmentKind(rawValue: raw) == expected)
        }
        // Ten distinct cases — no two documented values collapse into one.
        #expect(Set(Self.documentedRoles.map { $0.1 }).count == 10)

        let future = """
        {"segmentId":"s","type":"outro","url":"https://example.invalid/s.mp3"}
        """
        let segment = try JSONDecoder().decode(AudioSegment.self, from: Data(future.utf8))
        #expect(segment.kind == .unknown("outro"))
        #expect(segment.kind.rawValue == "outro")
    }

    @Test("the legacy client-only roles are not silently mapped onto documented ones")
    func legacyClientRolesStayUnknown() throws {
        // "body" and "takeaway" were client inventions the route never sends.
        // They must stay recoverable as what they are, not become `.summary`
        // or `.takeaways`.
        for raw in ["body", "takeaway", "Greeting", ""] {
            #expect(AudioSegmentKind(rawValue: raw) == .unknown(raw))
        }
    }

    // MARK: - Additive and absent fields

    @Test("a future type and an extra top-level key decode without throwing")
    func futureTypeAndExtraTopLevelKeyDecode() throws {
        let json = """
        {"version":2,"bookId":"b","chapterNumber":3,"tone":"direct","variant":"medium","expiresAt":"2026-09-26T18:00:00.000Z","narrator":{"voice":"v2"},"segments":[{"segmentId":"outro","type":"outro","url":"https://example.invalid/o.mp3","contentLength":10,"rangeSupported":true,"loudness":-14}]}
        """
        for decoder in Self.decoders {
            let plan = try decoder.decode(AudioNarrationPlan.self, from: Data(json.utf8))
            #expect(plan.version == 2)
            #expect(plan.segments.count == 1)
            #expect(plan.segments[0].kind == .unknown("outro"))
        }
    }

    @Test("absent additive fields decode as absent, never as a failure")
    func absentAdditiveFieldsDecode() throws {
        let json = """
        {"bookId":"b","chapterNumber":1,"segments":[{"segmentId":"summary","type":"summary","url":"https://example.invalid/s.mp3"}]}
        """
        let plan = try JSONDecoder().decode(AudioNarrationPlan.self, from: Data(json.utf8))
        #expect(plan.version == nil)
        #expect(plan.tone == nil)
        #expect(plan.variant == nil)
        #expect(plan.expiresAt == nil)
        #expect(plan.segments[0].contentLength == nil)
        #expect(plan.segments[0].text == nil)
        #expect(plan.segments[0].rangeSupported == nil)
        #expect(plan.segments[0].durationSeconds == nil)
    }

    @Test("an unparseable expiresAt is unknown, not a failed plan")
    func malformedExpiryIsUnknown() throws {
        let json = """
        {"bookId":"b","chapterNumber":1,"expiresAt":"soon","segments":[{"segmentId":"summary","type":"summary","url":"https://example.invalid/s.mp3"}]}
        """
        for decoder in Self.decoders {
            let plan = try decoder.decode(AudioNarrationPlan.self, from: Data(json.utf8))
            #expect(plan.expiresAt == nil)
            #expect(plan.segments.count == 1)
        }
    }

    @Test("the encoder writes the canonical deployed shape, which decodes back unchanged")
    func encodesCanonicalDeployedShape() throws {
        let plan = try JSONDecoder().decode(AudioNarrationPlan.self, from: Self.deployedBytes())
        let encoded = try JSONEncoder().encode(plan)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["plan"] == nil, "the canonical shape is the raw plan, never an envelope")
        #expect(object["expiresAt"] as? String == "2026-09-26T18:00:00.000Z")
        let segments = try #require(object["segments"] as? [[String: Any]])
        #expect(segments.first?["type"] as? String == "userGreeting")
        #expect(segments.first?["kind"] == nil)
        #expect(try JSONDecoder().decode(AudioNarrationPlan.self, from: encoded) == plan)
    }
}
