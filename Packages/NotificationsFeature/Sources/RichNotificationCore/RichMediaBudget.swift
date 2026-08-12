import Foundation

/// The explicit, named bounds a notification service extension may spend while
/// fetching rich-notification media.
///
/// Every number here is a budget the extension is *held to*, not a hope. The
/// notification service extension runs under a hard system memory limit (24 MB
/// on current iOS) and a ~30 s wall-clock allowance; exceeding either gets the
/// extension **killed**, and a killed extension is worse than a plain
/// notification because the enrichment work is thrown away mid-flight.
/// `BoundedRichMediaLoader` therefore refuses work it cannot finish inside
/// these bounds and degrades to the plain notification instead.
///
/// The values are deliberately far inside the system ceilings so that the app
/// never approaches the kill threshold:
///
/// | Bound | Value | Why |
/// |---|---|---|
/// | `maxByteCount` | 2 MB | Compressed body held in memory at once. ~8% of the 24 MB extension limit. |
/// | `maxDecodedByteCount` | 12 MB | Ceiling on what the *system* will spend decoding the image (width × height × 4). Half the extension limit. |
/// | `deadline` | 5 s | Whole-fetch wall clock, well inside the ~30 s service-extension allowance. |
/// | `connectTimeout` | 5 s | Per-request timeout handed to `URLSession`. |
///
/// Bounds are compared with `<=`: a payload *at* the limit is accepted, one byte
/// over is refused. `BoundedRichMediaLoaderTests` pins both edges.
public struct RichMediaBudget: Sendable, Equatable {

    /// Maximum number of bytes of compressed media the extension will hold.
    /// Enforced twice: against the declared `Content-Length` *before* any body
    /// byte is read, and against the running total while streaming (a server
    /// may lie about, or omit, `Content-Length`).
    public let maxByteCount: Int

    /// Maximum estimated decoded size, in bytes, of the image the extension is
    /// willing to hand to the system (`pixelWidth × pixelHeight × 4`).
    /// Measured from the image's own header bytes — never assumed.
    public let maxDecodedByteCount: Int

    /// Whole-fetch wall-clock deadline, in seconds, measured on the injected clock.
    public let deadline: TimeInterval

    /// Per-request network timeout, in seconds, handed to `URLSession`.
    public let connectTimeout: TimeInterval

    /// Hosts the extension is permitted to fetch media from. A candidate host
    /// matches when it equals a suffix exactly or is a subdomain of it.
    ///
    /// This is a **privacy** bound, not a convenience: the push payload is
    /// attacker-influenceable input, and fetching an arbitrary host would
    /// disclose the device IP, the moment the user received a notification, and
    /// therefore their reading rhythm, to a third party.
    public let allowedHostSuffixes: [String]

    /// Response MIME types the extension will accept. The declared type must
    /// also agree with the bytes actually received.
    public let allowedMIMETypes: [String]

    public init(
        maxByteCount: Int,
        maxDecodedByteCount: Int,
        deadline: TimeInterval,
        connectTimeout: TimeInterval,
        allowedHostSuffixes: [String],
        allowedMIMETypes: [String]
    ) {
        self.maxByteCount = maxByteCount
        self.maxDecodedByteCount = maxDecodedByteCount
        self.deadline = deadline
        self.connectTimeout = connectTimeout
        self.allowedHostSuffixes = allowedHostSuffixes
        self.allowedMIMETypes = allowedMIMETypes
    }

    /// The budget the shipping notification service extension runs under.
    public static let standard = RichMediaBudget(
        maxByteCount: 2_000_000,
        maxDecodedByteCount: 12_000_000,
        deadline: 5,
        connectTimeout: 5,
        allowedHostSuffixes: ["chapterflow.ca"],
        allowedMIMETypes: ["image/jpeg", "image/png", "image/gif", "image/webp"]
    )

    /// True when `host` is the exact allowed host or a subdomain of one.
    /// Comparison is case-insensitive; a trailing root dot is normalized away.
    public func allowsHost(_ host: String?) -> Bool {
        guard let host, !host.isEmpty else { return false }
        var candidate = host.lowercased()
        if candidate.hasSuffix(".") { candidate.removeLast() }
        guard !candidate.isEmpty else { return false }
        return allowedHostSuffixes.contains { suffix in
            let allowed = suffix.lowercased()
            return candidate == allowed || candidate.hasSuffix("." + allowed)
        }
    }

    /// True when `mimeType` (ignoring any `; charset=` parameters and case) is
    /// one of the accepted media types.
    public func allowsMIMEType(_ mimeType: String?) -> Bool {
        guard let normalized = Self.normalizedMIMEType(mimeType) else { return false }
        return allowedMIMETypes.contains { $0.lowercased() == normalized }
    }

    /// Lowercased MIME type with parameters and whitespace stripped, or `nil`
    /// when absent/empty. An absent type is never treated as an allowed type.
    public static func normalizedMIMEType(_ mimeType: String?) -> String? {
        guard let mimeType else { return nil }
        let base = mimeType.split(separator: ";", maxSplits: 1).first ?? ""
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }
}
