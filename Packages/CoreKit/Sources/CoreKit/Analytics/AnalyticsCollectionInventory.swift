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

    /// Optional-analytics emitters that flow through the consent-gated analytics
    /// facade: the typed funnel plus the known `.custom` MetricKit diagnostic
    /// counters (`MetricKitCrashSubscriber`). All are dropped until consent is
    /// granted.
    public static var optionalAnalytics: [Signal] {
        let funnel = AnalyticsEvent.funnelSurface.map { event in
            Signal(
                name: event.name,
                consentClass: .optionalAnalytics,
                fields: Array(event.properties.keys)
            )
        }
        let metricKit = [
            "metrickit_crash",
            "metrickit_hang",
            "metrickit_cpu_exception",
            "metrickit_disk_write_exception"
        ].map { Signal(name: $0, consentClass: .optionalAnalytics, fields: ["count"]) }
        return funnel + metricKit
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
