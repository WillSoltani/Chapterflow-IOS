import Foundation

/// Test-side mirrors of the two DEPLOYED analytics routes (CL-067). Every body
/// the native client sends is checked against these, so a request the server
/// would reject (400) or silently strip cannot pass a test.
///
/// Source: deployed backend `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/me/analytics/track/route.ts` and `.../beacon/route.ts`.
enum DeployedAnalyticsRoutes {
    static let trackPath = "/book/me/analytics/track"
    static let beaconPath = "/book/me/analytics/beacon"

    /// `track/route.ts:21-29`:
    /// ```
    /// const ALLOWED_EVENTS: ReadonlySet<ReaderFunnelEvent> = new Set([
    ///   "example_expanded", "depth_changed", "quiz_full_bank_opened",
    ///   "commitment_reached", "next_chapter_started", "time_to_first_action",
    ///   "pattern_picked",
    /// ]);
    /// ```
    static let trackAllowlist: Set<String> = [
        "example_expanded", "depth_changed", "quiz_full_bank_opened",
        "commitment_reached", "next_chapter_started", "time_to_first_action",
        "pattern_picked"
    ]

    /// `beacon/route.ts:15`:
    /// `const VALID_BEACON_TYPES = new Set(["session_context", "performance", "navigation"]);`
    static let beaconTypes: Set<String> = ["session_context", "performance", "navigation"]

    /// `beacon/route.ts:18`: `const MAX_PAYLOAD_KEYS = 20;`
    static let beaconMaxPayloadKeys = 20

    /// Keys of the retired native envelopes (`{"events":[...]}` batches and the
    /// `{name, properties, timestamp}` event). No body may carry any of them.
    static let retiredEnvelopeKeys: Set<String> = ["events", "name", "properties", "timestamp"]

    /// Violations of `POST /book/me/analytics/track`, or `[]` when valid.
    ///
    /// `track/route.ts:34-69`:
    /// ```
    /// const body = requireBodyObject(await req.json());          // object, not array (http.ts:321-326)
    /// const event = typeof body.event === "string" ? body.event : "";
    /// if (!ALLOWED_EVENTS.has(event)) return bookErr(req, 400, "invalid_event", ...);
    /// const bookId = typeof body.bookId === "string" ? body.bookId.trim() : "";
    /// if (!bookId) return bookErr(req, 400, "missing_book_id", "bookId is required");
    /// // Whitelist the payload to known scalar fields ...
    /// chapterNumber: number (finite); depth: "simple" | "standard" | "deeper";
    /// fromIndex, revealedCount, msToFirstAction, nextChapterNumber: number (finite);
    /// patternId: string, 1...120 chars
    /// ```
    /// A key outside that whitelist, or one of the wrong type, is dropped by the
    /// server, so the client would be claiming a field it does not deliver.
    static func trackViolations(_ data: Data) -> [String] {
        guard let object = jsonObject(data) else { return ["body is not a single JSON object"] }
        var violations = retiredKeyViolations(object)
        guard let event = object["event"] as? String, trackAllowlist.contains(event) else {
            return violations + ["invalid_event: \(String(describing: object["event"]))"]
        }
        let bookId = (object["bookId"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        if bookId.isEmpty { violations.append("missing_book_id") }
        for (key, value) in object where key != "event" && key != "bookId" {
            switch key {
            case "chapterNumber", "fromIndex", "revealedCount", "msToFirstAction", "nextChapterNumber":
                if !isFiniteNumber(value) { violations.append("\(key) is not a finite number") }
            case "depth":
                if !["simple", "standard", "deeper"].contains(value as? String ?? "") {
                    violations.append("depth is not simple|standard|deeper")
                }
            case "patternId":
                let length = (value as? String)?.count ?? 0
                if !(1...120).contains(length) { violations.append("patternId is not a 1-120 char string") }
            default:
                violations.append("\(key) is not whitelisted by track/route.ts:46-69 (the server drops it)")
            }
        }
        return violations
    }

    /// Violations of `POST /book/me/analytics/beacon`, or `[]` when valid.
    ///
    /// `beacon/route.ts:98-128`:
    /// ```
    /// body = await req.json();                       // else 400 invalid_json
    /// if (!body || typeof body !== "object" || Array.isArray(body))
    ///   throw new BookApiError(400, "invalid_body", "Expected an object.");
    /// const { type, ...payload } = body;
    /// if (typeof type !== "string" || !VALID_BEACON_TYPES.has(type))
    ///   throw new BookApiError(400, "invalid_beacon_type", ...);
    /// for (const [k, v] of Object.entries(payload)) {
    ///   if (keyCount >= MAX_PAYLOAD_KEYS) break;      // keys beyond 20 are dropped
    ///   if (typeof v === "string" || typeof v === "number" || typeof v === "boolean") { ... }
    /// }                                               // non-primitive values are stripped
    /// ```
    static func beaconViolations(_ data: Data) -> [String] {
        guard let object = jsonObject(data) else { return ["invalid_body: not a single JSON object"] }
        var violations = retiredKeyViolations(object)
        guard let type = object["type"] as? String, beaconTypes.contains(type) else {
            return violations + ["invalid_beacon_type: \(String(describing: object["type"]))"]
        }
        let payload = object.filter { $0.key != "type" }
        if payload.count > beaconMaxPayloadKeys {
            violations.append("\(payload.count) payload keys exceeds MAX_PAYLOAD_KEYS \(beaconMaxPayloadKeys)")
        }
        for (key, value) in payload where !isPrimitive(value) {
            violations.append("\(key) is not a string, number or boolean (the server strips it)")
        }
        return violations
    }

    /// Violations of whichever deployed route `path` names; an unknown path is a violation.
    static func violations(path: String, payload: Data) -> [String] {
        switch path {
        case trackPath: return trackViolations(payload)
        case beaconPath: return beaconViolations(payload)
        default: return ["\(path) is not a deployed analytics route"]
        }
    }

    // MARK: - Helpers

    static func jsonObject(_ data: Data) -> [String: Any]? {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return value as? [String: Any]
    }

    private static func retiredKeyViolations(_ object: [String: Any]) -> [String] {
        retiredEnvelopeKeys.intersection(object.keys).sorted().map { "carries the retired envelope key \($0)" }
    }

    private static func isFiniteNumber(_ value: Any) -> Bool {
        guard let number = value as? NSNumber, !isBoolean(number) else { return false }
        return number.doubleValue.isFinite
    }

    private static func isPrimitive(_ value: Any) -> Bool {
        value is String || value is NSNumber
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}
