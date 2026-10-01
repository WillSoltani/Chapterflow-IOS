import Foundation
import CoreKit

// MARK: - Server-Sent Events (endpoint-agnostic)

// Why this exists: several deployed routes answer `text/event-stream`
// (`book/books/[bookId]/ask/route.ts:237-244, :384-391`, and the reflection
// feedback route), framing every event as `data: <json>\n\n`. This file knows
// nothing about any one route. It turns bytes into events; a caller decides
// what an event means.
//
// It is a byte-level parser on purpose. `URLSession.AsyncBytes.lines` never
// yields the empty line that ends an event, and a byte split can fall inside a
// multi-byte UTF-8 character, inside `data:`, or between the two line feeds of
// an event boundary. Bytes are only decoded once a whole line is buffered, so
// every split yields the same events.

/// One dispatched Server-Sent Event (WHATWG HTML, "Interpreting an event stream").
public struct ServerSentEvent: Sendable, Equatable {
    /// The `event:` field, or `"message"` when the event named none.
    public let type: String
    /// The `data:` lines joined with `"\n"`.
    public let data: String
    /// The last `id:` seen on the stream (empty when none).
    public let lastEventID: String

    public init(type: String = "message", data: String, lastEventID: String = "") {
        self.type = type
        self.data = data
        self.lastEventID = lastEventID
    }

    /// `data` decoded as JSON into `T`, or `nil` when it is not valid JSON for
    /// `T` (a non-JSON line, or a `type` the caller's model does not know). A
    /// `nil` event is skipped by the caller; it never ends the stream, so later
    /// events still arrive.
    public func decodeJSON<T: Decodable>(_ type: T.Type) -> T? {
        try? JSONCoding.decoder.decode(T.self, from: Data(data.utf8))
    }
}

/// An incremental parser: feed it bytes in any split, read dispatched events.
///
/// Line endings may be `\n`, `\r\n` or `\r` (a `\r\n` split across two feeds is
/// one line end). Lines starting with `:` are comments. `data:` takes its value
/// with or without one leading space. A leading UTF-8 byte order mark is
/// ignored. `retry:` and unknown fields are ignored: the client never
/// reconnects on its own. An event is dispatched only by the blank line that
/// ends it; an event the stream never ended is not dispatched (the caller sees
/// the stream end without it).
public struct ServerSentEventParser: Sendable {
    private static let lineFeed: UInt8 = 0x0A
    private static let carriageReturn: UInt8 = 0x0D
    private static let colon: UInt8 = 0x3A
    private static let space: UInt8 = 0x20
    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    private var line: [UInt8] = []
    private var dataLines: [String] = []
    private var eventType = ""
    private var lastEventID = ""
    private var previousByteWasCarriageReturn = false
    private var isFirstLine = true

    public init() {}

    /// Feeds one byte. Returns the event this byte completed, if any.
    public mutating func consume(_ byte: UInt8) -> ServerSentEvent? {
        defer { previousByteWasCarriageReturn = byte == Self.carriageReturn }
        switch byte {
        case Self.lineFeed where previousByteWasCarriageReturn:
            return nil // the second half of a `\r\n` already ended the line
        case Self.lineFeed, Self.carriageReturn:
            return endLine()
        default:
            line.append(byte)
            return nil
        }
    }

    /// Feeds a chunk. Returns the events it completed, in order.
    public mutating func consume<Bytes: Sequence>(_ bytes: Bytes) -> [ServerSentEvent] where Bytes.Element == UInt8 {
        bytes.compactMap { consume($0) }
    }

    private mutating func endLine() -> ServerSentEvent? {
        var bytes = line[...]
        line.removeAll(keepingCapacity: true)
        if isFirstLine {
            isFirstLine = false
            if bytes.starts(with: Self.byteOrderMark) { bytes = bytes.dropFirst(Self.byteOrderMark.count) }
        }
        if bytes.isEmpty { return dispatch() }
        if bytes.first == Self.colon { return nil }

        let name: ArraySlice<UInt8>
        var value: ArraySlice<UInt8>
        if let colonIndex = bytes.firstIndex(of: Self.colon) {
            name = bytes[..<colonIndex]
            value = bytes[bytes.index(after: colonIndex)...]
            if value.first == Self.space { value = value.dropFirst() }
        } else {
            name = bytes
            value = []
        }
        let text = Self.decodeUTF8(value)
        switch Self.decodeUTF8(name) {
        case "data":
            dataLines.append(text)
        case "event":
            eventType = text
        case "id" where !text.contains("\u{0}"):
            lastEventID = text
        default:
            break
        }
        return nil
    }

    /// UTF-8 with U+FFFD for an invalid sequence, as the event-stream format
    /// requires. A failable decode would drop the whole line instead.
    private static func decodeUTF8(_ bytes: ArraySlice<UInt8>) -> String {
        // swiftlint:disable:next optional_data_string_conversion
        String(decoding: bytes, as: UTF8.self)
    }

    private mutating func dispatch() -> ServerSentEvent? {
        defer {
            dataLines.removeAll(keepingCapacity: true)
            eventType = ""
        }
        guard !dataLines.isEmpty else { return nil }
        return ServerSentEvent(
            type: eventType.isEmpty ? "message" : eventType,
            data: dataLines.joined(separator: "\n"),
            lastEventID: lastEventID
        )
    }
}

/// Why an event stream ended without the server finishing it. The stream never
/// retries itself: whether a new attempt is worth making is the caller's call.
public enum EventStreamFailure: Error, Sendable, Equatable, LocalizedError {
    /// No byte (headers included) arrived within this long.
    case noBytesTimeout(Duration)
    /// The stream was still open after this long.
    case overallCeilingExceeded(Duration)
    /// A 2xx response whose `Content-Type` is not `text/event-stream` (carried
    /// inside `AppError.decoding`); it is never read as an answer.
    case unexpectedContentType(String?)
    /// The conformer has no streaming transport (the `APIClientProtocol` default).
    case unsupported

    public var errorDescription: String? {
        switch self {
        case .noBytesTimeout, .overallCeilingExceeded:
            return "The response stopped arriving. Please try again."
        case .unexpectedContentType:
            return "We received something unexpected. Please try again."
        case .unsupported:
            return "This isn't available right now."
        }
    }
}

/// The time bounds of one stream attempt, enforced against the client's
/// injected clock.
public struct EventStreamLimits: Sendable, Equatable {
    /// The overall ceiling of every stream: an attempt still open after two
    /// minutes ends as ``EventStreamFailure/overallCeilingExceeded(_:)``.
    public static let standardOverallCeiling: Duration = .seconds(120)

    /// The longest wait for the next byte, response headers included.
    public let noBytesTimeout: Duration
    /// The longest an attempt may stay open, however steadily bytes arrive.
    public let overallCeiling: Duration

    public init(noBytesTimeout: Duration, overallCeiling: Duration) {
        self.noBytesTimeout = noBytesTimeout
        self.overallCeiling = overallCeiling
    }

    /// The endpoint's per-request `timeout` (60 s by default) as the no-bytes
    /// timeout, and ``standardOverallCeiling``. A buffering proxy can hold every
    /// byte until the server finishes, so the no-bytes timeout must cover a
    /// whole answer.
    public static func standard(for endpoint: Endpoint) -> EventStreamLimits {
        EventStreamLimits(
            noBytesTimeout: .milliseconds(Int64(endpoint.reliabilityPolicy.timeout * 1_000)),
            overallCeiling: standardOverallCeiling
        )
    }
}
