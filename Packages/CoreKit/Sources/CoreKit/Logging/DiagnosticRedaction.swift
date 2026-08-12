import Foundation

/// The single redaction pass every diagnostic string crosses before it is
/// emitted — to unified logging as `.public`, to a crash breadcrumb, or to a
/// crash-report attachment (WP-OBS-02).
///
/// Two properties are enforced here rather than at ~150 scattered call sites,
/// because a call site can be added without review and a choke point cannot:
///
/// - **No PII, ever.** The identifier shapes this repository actually produces
///   are removed: an email, a `Bearer` credential, a bare JWT with no scheme
///   prefix, an `AccountContext.accountID` (a raw Cognito subject, in UUID
///   form, which is interpolated into durable cache keys that failure paths
///   log), an APNs hex device token or any long hex digest, and any absolute
///   URL — whose path carries a book identifier and whose query carries the
///   user's search text.
/// - **Bounded cost.** The input is truncated to ``maxMessageBytes`` *before*
///   any regular expression runs. This ordering is not cosmetic: the previous
///   implementation ran `NSRegularExpression` over the caller's string at its
///   full length, and a 200,000-character message took over ten minutes of CPU
///   to scrub. A diagnostic path must never become the outage.
///
/// The two properties interact, and the interaction is where a value escapes:
/// bounding first means the cut can land *inside* an identifier, and a value the
/// cut runs through no longer matches its own pattern — its surviving prefix
/// would be emitted verbatim and stamped `.public`. ``bounded(_:)`` therefore
/// never ends a truncated message inside a run of identifier characters: when
/// the cut falls mid-run it drops the whole partial run, so what reaches the
/// rules is either a complete value they can match or nothing at all. Dropping a
/// truncated word is the safe direction; emitting 28 characters of a Cognito
/// subject is not.
///
/// Redaction is deliberately lossy in one direction only. It removes values the
/// app must not disclose; it never invents one, and it preserves the structural
/// text around a removed value (`notebook.entries.[id]`, `Bearer [token]`) so
/// the reader can still tell *where* the failure was. Diagnosability lives in
/// the closed vocabulary around the hole, never in the hole's contents.
public enum DiagnosticRedaction {

    /// The maximum size of any single emitted diagnostic string, in UTF-8
    /// bytes. A message longer than this is truncated with a visible marker, so
    /// a reader is told the text was cut rather than silently shown a prefix.
    public static let maxMessageBytes = 1024

    /// Marker appended to a truncated message. Counted inside the bound.
    static let truncationMarker = "…[truncated]"

    /// Placeholders. Each names the CLASS of the removed value so the shape of
    /// the failure survives redaction.
    enum Placeholder {
        static let email = "[email]"
        static let token = "[token]"
        static let identifier = "[id]"
        static let url = "[url]"
    }

    // MARK: - Patterns

    /// Ordered because the rules overlap: a `Bearer` credential is matched with
    /// its scheme word first so the word survives, a JWT is matched before the
    /// generic long-token rules, and a URL is collapsed only after any email or
    /// credential embedded in it has already been removed.
    private static let rules: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(pattern: String, template: String)] = [
            // "Bearer <credential>" — keep the scheme word, drop the secret.
            (#"(?i)(Bearer\s+)[A-Za-z0-9._\-]+"#, "$1" + Placeholder.token),
            // A bare JWT (no scheme prefix): two or three base64url segments.
            (#"\beyJ[A-Za-z0-9_\-]{4,}\.[A-Za-z0-9_\-]{4,}(?:\.[A-Za-z0-9_\-]+)?"#,
             Placeholder.token),
            (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, Placeholder.email),
            // Any absolute URL: its path carries content identifiers and its
            // query carries user-typed text. The route a reader actually needs
            // is carried structurally by `APIRequestObservation`, not by this.
            (#"[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'<>]*"#, Placeholder.url),
            // A UUID — the shape of `AccountContext.accountID` and of every
            // local mutation/commitment/entry identifier.
            (#"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#,
             Placeholder.identifier),
            // A long hex run: an APNs device token, a storage-namespace digest,
            // or any other opaque handle.
            (#"(?i)\b[0-9a-f]{32,}\b"#, Placeholder.identifier)
        ]
        return specs.map { spec in
            // Every pattern is a compile-time constant literal reviewed here, so
            // construction cannot fail at runtime.
            // swiftlint:disable:next force_try
            (try! NSRegularExpression(pattern: spec.pattern), spec.template)
        }
    }()

    // MARK: - API

    /// Redacts a single diagnostic string and bounds its length.
    ///
    /// Bounding happens first: an unbounded input must not be able to spend
    /// unbounded CPU inside the regular-expression engine.
    public static func redact(_ value: String) -> String {
        var result = bounded(value)
        for rule in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = rule.regex.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: rule.template
            )
        }
        // A replacement can only shrink or modestly grow the string; re-bound so
        // the emitted value honours the declared limit either way.
        return bounded(result)
    }

    /// Redacts every value of a metadata dictionary. Keys are closed vocabulary
    /// chosen by the emitter, so only values are rewritten.
    public static func redact(_ dictionary: [String: String]) -> [String: String] {
        dictionary.mapValues(redact)
    }

    // MARK: - Bounding

    /// Truncates to ``maxMessageBytes`` UTF-8 bytes on a Character boundary,
    /// leaving room for the truncation marker inside the bound — and never
    /// leaving a partial identifier behind the cut.
    ///
    /// A cut that lands inside a value defeats the rule that would have removed
    /// it: half a UUID matches no UUID pattern, half a JWT matches no JWT
    /// pattern, and half an email matches no email pattern, so the fragment
    /// would survive the pass it was supposed to die in. When the character at
    /// the cut is one an identifier can contain, the trailing partial run is
    /// dropped as well. Separators (a space, a quote, `=`, `'`) end a value, so a
    /// cut on one leaves the preceding value complete and the rules still see it.
    static func bounded(_ value: String) -> String {
        guard value.utf8.count > maxMessageBytes else { return value }

        let budget = maxMessageBytes - truncationMarker.utf8.count
        var kept = ""
        kept.reserveCapacity(budget)
        var used = 0
        var characterAtCut: Character?
        for character in value {
            let width = String(character).utf8.count
            guard used + width <= budget else {
                characterAtCut = character
                break
            }
            kept.append(character)
            used += width
        }

        if let characterAtCut, isIdentifierCharacter(characterAtCut) {
            while let last = kept.last, isIdentifierCharacter(last) {
                kept.removeLast()
            }
        }
        return kept + truncationMarker
    }

    /// Whether `character` can appear *inside* one of the values the rules
    /// remove: the union of their alphabets — letters, digits, and the symbols
    /// that occur within a UUID, a hex digest, a base64url JWT segment, an email
    /// address and an absolute URL.
    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        if character.isLetter || character.isNumber { return true }
        return "-_.+%@:/".contains(character)
    }
}

// MARK: - Compatibility

/// The historical name for the redaction pass. Retained because it is the API
/// the crash-reporting surface and its tests already depend on; it forwards to
/// ``DiagnosticRedaction`` so there is exactly one implementation.
public enum PIIScrubber {
    /// Replaces every disclosable value in `value` with a class placeholder and
    /// bounds the result. See ``DiagnosticRedaction/redact(_:)-(String)``.
    public static func scrub(_ value: String) -> String {
        DiagnosticRedaction.redact(value)
    }

    /// Scrubs all values in a string dictionary.
    public static func scrub(_ dictionary: [String: String]) -> [String: String] {
        DiagnosticRedaction.redact(dictionary)
    }
}
