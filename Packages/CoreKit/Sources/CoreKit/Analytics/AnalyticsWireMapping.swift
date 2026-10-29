import Foundation

/// The deployed beacon route's coarse category for a signal
/// (`me/analytics/beacon/route.ts:15`, `VALID_BEACON_TYPES`).
///
/// The category only sorts a signal into one of the three types the server
/// accepts; the signal's own meaning travels unchanged in the body's `event`
/// key (CL-067, invariant 8).
public enum AnalyticsBeaconType: String, Sendable, Equatable, CaseIterable {
    /// Lifecycle and in-session outcomes (open, sign-in, a quiz result, a share).
    case sessionContext = "session_context"
    /// MetricKit crash, hang and resource counters.
    case performance
    /// The reader moved to a screen or a piece of content.
    case navigation
}

/// Why a recorded signal has no deployed-valid request. A record that fails
/// to map is discarded and counted, never sent (invariants 8 and 10).
enum AnalyticsWireMappingFailure: Error, Sendable, Equatable {
    /// The name is not a signal of ``AnalyticsCollectionSurface``.
    case unknownSignal
    /// The record carries a field its signal does not declare (for example a
    /// record queued by an older build under a since-renamed key).
    case undeclaredField
    /// More payload keys than the route keeps (`beacon/route.ts:18`).
    case tooManyFields
    /// The body could not be encoded as a JSON object.
    case unencodable
}

/// The ONE total mapping from every collected signal to exactly one request a
/// deployed analytics route accepts (CL-067).
///
/// **Routes.** `POST /book/me/analytics/track` accepts only the seven
/// reader-funnel events of `track/route.ts:21-29`. A signal may use it only
/// when it IS one of those events; none of the native signals is, and no
/// signal is ever renamed into one (`chapter_opened` is not
/// `next_chapter_started`). So every signal goes to
/// `POST /book/me/analytics/beacon` as one object:
/// `{"type": <beacon type>, "event": <signal name>, "occurredAt": <ISO-8601>,
/// <declared field>: <string>, ...}`. That is valid for `beacon/route.ts`:
/// `type` is one of `VALID_BEACON_TYPES` (`:15`), there are at most 20 other
/// keys (`:18`) and every value is a string (`:119-128`).
///
/// **Totality.** The beacon type comes from the signal itself
/// (``AnalyticsCollectionSurface/Signal/beaconType``), so every signal of the
/// surface maps by construction; `AnalyticsWireContractTests` walks the whole
/// surface through the client and validates each body against mirrors of both
/// routes.
enum AnalyticsWireMapping {
    /// Keys every beacon carries in addition to its signal's declared fields.
    /// `docs/privacy-inventory.json` `beaconEnvelopeFields` lists the same set.
    static let envelopeFields = ["event", "occurredAt", "type"]

    /// `beacon/route.ts:18` `MAX_PAYLOAD_KEYS`: keys after `type`.
    static let maxPayloadKeys = 20

    /// Every optional-analytics signal by name: the only names that can be sent.
    static let signalsByName: [String: AnalyticsCollectionSurface.Signal] = Dictionary(
        AnalyticsCollectionSurface.optionalAnalytics.map { ($0.name, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    /// The beacon body for a recorded signal (sent to
    /// `DefaultAnalyticsClient.Path.beacon`), or why it has none.
    static func body(for record: AnalyticsSignalRecord) -> Result<Data, AnalyticsWireMappingFailure> {
        guard let signal = signalsByName[record.name], let type = signal.beaconType else {
            return .failure(.unknownSignal)
        }
        guard Set(record.properties.keys).isSubset(of: signal.fields) else {
            return .failure(.undeclaredField)
        }
        var object: [String: String] = record.properties
        object["type"] = type.rawValue
        object["event"] = record.name
        object["occurredAt"] = record.timestamp.formatted(.iso8601)
        guard object.count - 1 <= maxPayloadKeys else { return .failure(.tooManyFields) }
        guard let body = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return .failure(.unencodable)
        }
        return .success(body)
    }

    /// Whether a name can be sent at all: checked before an event is queued,
    /// so an unregistered name is counted at the call instead of stored.
    static func canMap(name: String, properties: [String: String]) -> Bool {
        guard let signal = signalsByName[name], signal.beaconType != nil else { return false }
        return Set(properties.keys).isSubset(of: signal.fields)
    }

    /// Whether a 2xx answer says the server declined the event: the beacon's
    /// `{"accepted": false, "reason": "analytics_disabled" | "analytics_not_configured"}`
    /// (`beacon/route.ts:88-96`). `track`'s `{"recorded": false}` is not a
    /// decline (`track/route.ts:79`). A declined event is resolved, never
    /// re-sent, and never changes consent (invariant 9).
    static func isDeclined(responseBody: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: responseBody) as? [String: Any],
              let accepted = object["accepted"] as? Bool
        else { return false }
        return accepted == false
    }
}

// MARK: - Typed funnel categories

extension AnalyticsEvent {
    /// The beacon category of each typed funnel event. Exhaustive, so a new
    /// case cannot ship without one; `.custom` names take theirs from
    /// ``AnalyticsCollectionSurface/customAndBeaconSignals``.
    var beaconType: AnalyticsBeaconType? {
        switch self {
        case .onboardingStep, .bookStarted, .chapterOpened, .quizStarted, .paywallViewed,
             .notificationOpened:
            return .navigation
        case .appOpen, .signIn, .signOut, .chapterCompleted, .quizSubmitted, .purchase,
             .referralShared, .notificationPrimingShown, .notificationPrimingAccepted,
             .notificationPrimingDismissed, .notificationOSGranted, .notificationOSDenied,
             .notificationProvisionalGranted, .notificationSent, .notificationReceived,
             .reviewCompleted, .share:
            return .sessionContext
        case .custom:
            return nil
        }
    }
}
