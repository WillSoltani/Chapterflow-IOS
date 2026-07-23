import Foundation

/// The complete, machine-walkable surface of signals the app collects (CF-054).
///
/// This is the runtime source of truth the reconciliation test compares against
/// the committed `docs/privacy-inventory.json`. If an emitter exists here that
/// is missing from the inventory (or vice versa), the test fails — the
/// falsifiable version of the privacy-manifest reconciliation obligation.
public enum AnalyticsCollectionSurface {
    /// One collected signal: its stable wire name and the field keys it carries.
    public struct Signal: Sendable, Equatable {
        public let name: String
        /// The consent class gate applied to this signal.
        public let consentClass: ConsentClass
        /// The field keys collected with the signal, sorted for stable compare.
        public let fields: [String]

        public init(name: String, consentClass: ConsentClass, fields: [String]) {
            self.name = name
            self.consentClass = consentClass
            self.fields = fields.sorted()
        }
    }

    /// Every free-form emitter that flows through the consent-gated facade by a
    /// caller-supplied name rather than a typed ``AnalyticsEvent`` case: the
    /// `.custom(name:)` calls (MetricKit diagnostic counters + `quiz_passed`) and
    /// the `beacon(_:)` calls (`app_background`). Because these names are not
    /// enforced by the enum, they are the emitters a new call site can add
    /// silently — so `PrivacyInventoryReconciliationTests` scans the real source
    /// for `.custom(name:)`/`beacon(...)` literals and fails unless the emitted
    /// name set equals this registry exactly (CF-054, mechanical not by prose).
    public static let customAndBeaconSignals: [Signal] = [
        Signal(name: "metrickit_crash", consentClass: .optionalAnalytics, fields: ["count"]),
        Signal(name: "metrickit_hang", consentClass: .optionalAnalytics, fields: ["count"]),
        Signal(name: "metrickit_cpu_exception", consentClass: .optionalAnalytics, fields: ["count"]),
        Signal(name: "metrickit_disk_write_exception", consentClass: .optionalAnalytics, fields: ["count"]),
        Signal(name: "quiz_passed", consentClass: .optionalAnalytics, fields: ["bookId", "chapter", "score"]),
        Signal(name: "app_background", consentClass: .optionalAnalytics, fields: [])
    ]

    /// Optional-analytics emitters that flow through the consent-gated analytics
    /// facade: the typed funnel plus the free-form `.custom`/`beacon` emitters in
    /// ``customAndBeaconSignals``. All are dropped until consent is granted.
    public static var optionalAnalytics: [Signal] {
        let funnel = AnalyticsEvent.funnelSurface.map { event in
            Signal(
                name: event.name,
                consentClass: .optionalAnalytics,
                fields: Array(event.properties.keys)
            )
        }
        return funnel + customAndBeaconSignals
    }

    /// Privacy-safe minimum diagnostics that run WITHOUT consent
    /// (D2-ANALYTICS-CONSENT: `OPTIONAL_ANALYTICS_OFF_MIN_DIAGNOSTICS`). These do
    /// not flow through the analytics facade and carry no identifiers or content.
    ///
    /// `api_observation_health` is `APIObservationHealthRecorder`'s snapshot; its
    /// allowed fields are exactly method, safe path, status, timing, requestId
    /// (AGENTS §12). `crash_report` is the always-on crash reporter.
    public static let requiredDiagnostics: [Signal] = [
        Signal(
            name: "api_observation_health",
            consentClass: .requiredDiagnostic,
            fields: ["method", "route", "status", "timing", "requestId"]
        ),
        Signal(
            name: "crash_report",
            consentClass: .requiredDiagnostic,
            fields: ["type", "count"]
        )
    ]

    /// Every collected signal, both consent classes.
    public static var allSignals: [Signal] { optionalAnalytics + requiredDiagnostics }
}

// MARK: - Committed inventory model

/// Typed model of `docs/privacy-inventory.json` (CF-054).
public struct PrivacyInventory: Decodable, Sendable, Equatable {
    public struct Entry: Decodable, Sendable, Equatable {
        public let name: String
        public let category: String
        public let consentClass: ConsentClass
        public let fields: [String]
    }

    public let schemaVersion: Int
    public let signals: [Entry]

    /// Decodes an inventory document from raw JSON data.
    public static func decode(from data: Data) throws -> PrivacyInventory {
        try JSONDecoder().decode(PrivacyInventory.self, from: data)
    }
}
