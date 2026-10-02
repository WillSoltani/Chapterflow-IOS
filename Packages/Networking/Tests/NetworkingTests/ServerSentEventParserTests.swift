import Foundation
import Testing
@testable import Networking

/// The deployed Ask framing, byte for byte (`~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/books/[bookId]/ask/route.ts`). Every event is
/// `data: ${JSON.stringify(...)}\n\n`:
/// - cached exit `:226-232`: `{ type: "token", text: chunk }` per ~3 words, then `{ type: "done" }`;
/// - live exit `:300-311`: one `{ type: "token", text: delta }` per model text delta, then `{ type: "done" }`;
/// - mid-stream failure `:336-341`: `{ type: "error", message, retryable: true }`, then close with no `done`
///   (`message` from `:328-334`).
/// The token texts carry multi-byte UTF-8 (a curly apostrophe, an em dash, an
/// emoji) so a byte split can fall inside a character.
enum DeployedAskFraming {
    static let tokenTexts = ["In Chapter 3, Clear\u{2019}s ", "loop \u{2014} cue, craving ", "and reward \u{1F4D8}."]

    static func tokenLine(_ text: String) -> String {
        // JSON.stringify key order: type, then text.
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return #"data: {"type":"token","text":"\#(escaped)"}"# + "\n\n"
    }

    static let doneLine = #"data: {"type":"done"}"# + "\n\n"
    static let errorLine = #"data: {"type":"error","message":"Something went wrong reaching the assistant. Please try again.","retryable":true}"# + "\n\n"

    /// A complete answer: three tokens, then `done` (route.ts:226-232 / :300-311).
    static var answerBody: String { tokenTexts.map(tokenLine).joined() + doneLine }
    /// A failed live stream: one token, then the error event and no `done` (route.ts:304, :336-341).
    static var failedBody: String { tokenLine(tokenTexts[0]) + errorLine }

    static var answerEvents: [ServerSentEvent] {
        tokenTexts.map { ServerSentEvent(data: String(tokenLine($0).dropFirst(6).dropLast(2))) }
            + [ServerSentEvent(data: #"{"type":"done"}"#)]
    }

    static var failedEvents: [ServerSentEvent] {
        [
            ServerSentEvent(data: String(tokenLine(tokenTexts[0]).dropFirst(6).dropLast(2))),
            ServerSentEvent(data: String(errorLine.dropFirst(6).dropLast(2))),
        ]
    }
}

/// A test-only model of the Ask events. The seam itself knows nothing about Ask
/// (invariant 10); this is how a caller reads it.
enum DeployedAskEvent: Decodable, Equatable {
    case token(String)
    case done
    case error(message: String, retryable: Bool)

    private enum CodingKeys: String, CodingKey { case type, text, message, retryable }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "token": self = .token(try container.decode(String.self, forKey: .text))
        case "done": self = .done
        case "error":
            self = .error(
                message: try container.decode(String.self, forKey: .message),
                retryable: try container.decode(Bool.self, forKey: .retryable)
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "unknown type")
        }
    }
}

@Suite("ServerSentEventParserTests")
struct ServerSentEventParserTests {

    private struct FramingCase {
        let name: String
        let body: String
        let events: [ServerSentEvent]
    }

    private func parse(_ chunks: [[UInt8]]) -> [ServerSentEvent] {
        var parser = ServerSentEventParser()
        return chunks.flatMap { parser.consume($0) }
    }

    private func everySplit(of body: String) -> [(offset: Int, events: [ServerSentEvent])] {
        let bytes = Array(body.utf8)
        return (0...bytes.count).map { offset in
            (offset, parse([Array(bytes[..<offset]), Array(bytes[offset...])]))
        }
    }

    @Test("the deployed ask framing (route.ts:227-232, :300-311, :336-341) split at every byte offset, CRLF, one-chunk body and a split multi-byte character yields the same events")
    func deployedFramingIsSplitInvariant() throws {
        let cases = [
            FramingCase(name: "answer", body: DeployedAskFraming.answerBody, events: DeployedAskFraming.answerEvents),
            FramingCase(name: "failed", body: DeployedAskFraming.failedBody, events: DeployedAskFraming.failedEvents),
            FramingCase(
                name: "answer CRLF",
                body: DeployedAskFraming.answerBody.replacingOccurrences(of: "\n", with: "\r\n"),
                events: DeployedAskFraming.answerEvents
            ),
            FramingCase(
                name: "failed CRLF",
                body: DeployedAskFraming.failedBody.replacingOccurrences(of: "\n", with: "\r\n"),
                events: DeployedAskFraming.failedEvents
            ),
            FramingCase(
                name: "answer CR",
                body: DeployedAskFraming.answerBody.replacingOccurrences(of: "\n", with: "\r"),
                events: DeployedAskFraming.answerEvents
            ),
        ]
        for testCase in cases {
            let bytes = Array(testCase.body.utf8)
            // One chunk (a buffering proxy delivers the whole body at once).
            #expect(parse([bytes]) == testCase.events, "\(testCase.name): one chunk")
            // One byte per chunk.
            #expect(parse(bytes.map { [$0] }) == testCase.events, "\(testCase.name): byte by byte")
            // Two chunks, split at every offset.
            for split in everySplit(of: testCase.body) {
                #expect(split.events == testCase.events, "\(testCase.name): split at byte \(split.offset)")
            }
        }

        // The splits above include each hard case; prove they are really there.
        let answer = Array(DeployedAskFraming.answerBody.utf8)
        let apostrophe = try #require(answer.firstIndex(of: 0xE2))
        #expect(answer[apostrophe + 1] & 0xC0 == 0x80, "offset \(apostrophe + 1) falls inside a multi-byte character")
        let boundary = try #require(answer.indices.first { answer[$0] == 0x0A && answer[$0 + 1] == 0x0A })
        #expect(answer[boundary + 1] == 0x0A, "offset \(boundary + 1) falls between the two line feeds of a boundary")
        #expect(Array(answer[2..<5]) == Array("ta:".utf8), "offset 2 falls inside `data:`")
        let crlf = Array(DeployedAskFraming.answerBody.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        #expect(crlf.contains(0x0D), "the CRLF case splits between \\r and \\n at some offset")

        // And the decoded meaning: the tokens in order, then done.
        let decoded = DeployedAskFraming.answerEvents.compactMap { $0.decodeJSON(DeployedAskEvent.self) }
        #expect(decoded == DeployedAskFraming.tokenTexts.map(DeployedAskEvent.token) + [.done])
        let failed = DeployedAskFraming.failedEvents.compactMap { $0.decodeJSON(DeployedAskEvent.self) }
        #expect(failed.last == .error(message: "Something went wrong reaching the assistant. Please try again.", retryable: true))
    }

    @Test("comment lines are ignored and data: is read with or without the space")
    func commentsAndOptionalSpace() {
        let body = ": keep-alive\n\ndata:{\"type\":\"done\"}\n\n: another comment\ndata: x\n\n"
        #expect(parse([Array(body.utf8)]) == [
            ServerSentEvent(data: #"{"type":"done"}"#),
            ServerSentEvent(data: "x"),
        ])
    }

    @Test("an unknown type and a non-JSON line are skipped by the reader without dropping later events")
    func unknownTypeAndNonJSONDoNotDropLaterEvents() {
        let body = #"data: {"type":"ping"}"# + "\n\n"
            + "data: not json at all\n\n"
            + DeployedAskFraming.tokenLine("after")
            + DeployedAskFraming.doneLine
        let events = parse([Array(body.utf8)])
        #expect(events.count == 4, "the parser yields every event; meaning is the reader's call")
        #expect(events.compactMap { $0.decodeJSON(DeployedAskEvent.self) } == [.token("after"), .done])
    }

    @Test("an event the stream never ended (no blank line) is not dispatched")
    func unterminatedEventIsNotDispatched() {
        let body = DeployedAskFraming.tokenLine("kept") + #"data: {"type":"done"}"# + "\n"
        #expect(parse([Array(body.utf8)]).compactMap { $0.decodeJSON(DeployedAskEvent.self) } == [.token("kept")])
    }

    @Test("an invalid UTF-8 byte becomes U+FFFD instead of dropping the line")
    func invalidUTF8IsReplaced() {
        let body = Array("data: a".utf8) + [0xFF] + Array("b\n\n".utf8)
        #expect(parse([body]) == [ServerSentEvent(data: "a\u{FFFD}b")])
    }

    @Test("multi-line data joins with a line feed; event, id and a leading byte order mark are handled")
    func fieldsAndByteOrderMark() {
        let body = [0xEF, 0xBB, 0xBF] + Array("event: note\nid: 7\ndata: one\ndata:two\nretry: 10\n\ndata\n\n".utf8)
        #expect(parse([body]) == [
            ServerSentEvent(type: "note", data: "one\ntwo", lastEventID: "7"),
            ServerSentEvent(type: "message", data: "", lastEventID: "7"),
        ])
    }
}
