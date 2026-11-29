import CoreKit
import Foundation

// CL-061. A caller-supplied value (a book id from a link, a pair code, a card
// id) must reach the API as exactly ONE path segment. `APIClient.makeRequest`
// joins base + path as a string, so an unencoded `?`, `#` or `/` in a value
// would re-shape an authenticated request (`abc?x=1` became a query). Every
// path literal therefore interpolates `value.pathSegment`, never the raw value
// (pinned by the source scan in `PathSegmentEncodingTests`).
//
// The property is parenthesis-free on purpose: the contract inventory generator
// (`scripts/contracts/generate_ios_native_inventory.py`) maps each `\(...)` in a
// path literal with a pattern that stops at the first `)`.
//
// Encoding cannot neutralise a dot segment: `.` and `..` are unreserved, and
// URL parsers treat them as navigation. `PathSegment.refuseUnsafeSegments(in:)`
// refuses them (and an empty segment) before any byte is sent.

extension String {
    /// This value percent-encoded as one URL path segment: every byte outside
    /// the RFC 3986 unreserved set (`A-Z a-z 0-9 - . _ ~`) is escaped.
    ///
    /// Catalog slugs, pair codes, Cognito subject UUIDs and journey ids are
    /// already unreserved, so they come out byte-identical. A value that cannot
    /// be encoded (an unpaired surrogate) becomes the empty segment, which
    /// `makeRequest` refuses.
    public var pathSegment: String {
        addingPercentEncoding(withAllowedCharacters: PathSegment.unreserved) ?? ""
    }
}

/// The one path-segment policy of the networking layer.
enum PathSegment {
    /// RFC 3986 §2.3 unreserved characters.
    static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Throws `.invalidInput` when any segment of `path` is empty, `.` or `..`
    /// (also in percent-encoded form, which WHATWG parsers treat as a dot), or
    /// when the path carries a query or fragment delimiter. Runs before the
    /// request is built, so a refused path never reaches the network.
    static func refuseUnsafeSegments(in path: String) throws {
        var segments = path.split(separator: "/", omittingEmptySubsequences: false)
        if path.hasPrefix("/") { segments.removeFirst() }
        for segment in segments {
            let decoded = segment.removingPercentEncoding ?? String(segment)
            if segment.isEmpty || decoded == "." || decoded == ".." || segment.contains("?") || segment.contains("#") {
                throw AppError.invalidInput("This link doesn't point to anything we can open.")
            }
        }
    }
}
