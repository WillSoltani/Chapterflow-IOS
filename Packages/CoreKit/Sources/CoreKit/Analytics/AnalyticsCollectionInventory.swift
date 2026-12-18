import Foundation

/// The complete, machine-walkable surface of signals the app collects (CF-054).
///
/// This is the runtime source of truth the reconciliation test compares against
/// the committed `docs/privacy-inventory.json`. If an emitter exists here that
/// is missing from the inventory (or vice versa), the test fails — the
/// falsifiable version of the privacy-manifest reconciliation obligation.
public enum AnalyticsCollectionSurface {
    /// One collected signal: its stable name and the field keys it carries.
    public struct Signal: Sendable, Equatable {
        public let name: String
        /// The consent class gate applied to this signal.
        public let consentClass: ConsentClass
        /// The field keys collected with the signal, sorted for stable compare.
        public let fields: [String]
        /// The deployed beacon category an optional-analytics signal is sent
        /// under (CL-067); `nil` for a required diagnostic, which never goes
        /// through the analytics facade.
        public let beaconType: AnalyticsBeaconType?

        public init(
            name: String,
            consentClass: ConsentClass,
            fields: [String],
            beaconType: AnalyticsBeaconType? = nil
        ) {
            self.name = name
            self.consentClass = consentClass
            self.fields = fields.sorted()
            self.beaconType = beaconType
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
        Signal(name: "metrickit_crash", consentClass: .optionalAnalytics, fields: ["count"],
               beaconType: .performance),
        Signal(name: "metrickit_hang", consentClass: .optionalAnalytics, fields: ["count"],
               beaconType: .performance),
        Signal(name: "metrickit_cpu_exception", consentClass: .optionalAnalytics, fields: ["count"],
               beaconType: .performance),
        Signal(name: "metrickit_disk_write_exception", consentClass: .optionalAnalytics, fields: ["count"],
               beaconType: .performance),
        Signal(name: "quiz_passed", consentClass: .optionalAnalytics, fields: ["bookId", "chapter", "score"],
               beaconType: .sessionContext),
        Signal(name: "app_background", consentClass: .optionalAnalytics, fields: [],
               beaconType: .sessionContext)
    ]

    /// Optional-analytics emitters that flow through the consent-gated analytics
    /// facade: the typed funnel plus the free-form `.custom`/`beacon` emitters in
    /// ``customAndBeaconSignals``. All are dropped until consent is granted.
    public static var optionalAnalytics: [Signal] {
        let funnel = AnalyticsEvent.funnelSurface.map { event in
            Signal(
                name: event.name,
                consentClass: .optionalAnalytics,
                fields: Array(event.properties.keys),
                beaconType: event.beaconType
            )
        }
        return funnel + customAndBeaconSignals
    }

    /// Privacy-safe minimum diagnostics that run WITHOUT consent
    /// (D2-ANALYTICS-CONSENT: `OPTIONAL_ANALYTICS_OFF_MIN_DIAGNOSTICS`). These do
    /// not flow through the analytics facade and carry no identifiers or content.
    ///
    /// Both rows are GROUNDED in the real always-on emitter types rather than
    /// hand-authored, so reconciliation against `docs/privacy-inventory.json` is
    /// falsifiable instead of a self-comparison:
    ///
    /// - `api_observation_health` exposes exactly
    ///   ``APIObservationHealthRecorder/privacySafeDiagnosticFieldKeys`` — the
    ///   curated projection of the recorder's `APIRequestObservation` snapshot.
    /// - `crash_report` reflects the real ``CrashBreadcrumb`` payload that the
    ///   always-on ``CrashReporter`` (Sentry-backed) surface emits via
    ///   `addBreadcrumb`, so it can never name a field the emitter does not carry.
    public static var requiredDiagnostics: [Signal] {
        [
            Signal(
                name: "api_observation_health",
                consentClass: .requiredDiagnostic,
                fields: APIObservationHealthRecorder.privacySafeDiagnosticFieldKeys
            ),
            Signal(
                name: "crash_report",
                consentClass: .requiredDiagnostic,
                fields: Self.crashDiagnosticFieldKeys
            )
        ]
    }

    /// Field keys of the always-on crash diagnostic, reflected from the real
    /// ``CrashBreadcrumb`` payload that ``CrashReporter`` emits to its
    /// Sentry-backed sink. Deriving these by reflection (not a hand-authored
    /// literal) is what makes `crash_report` falsifiable: it cannot claim a field
    /// the real emitter type does not carry.
    static var crashDiagnosticFieldKeys: [String] {
        Mirror(reflecting: CrashBreadcrumb(category: "", message: ""))
            .children.compactMap(\.label)
    }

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
