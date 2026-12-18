import Foundation

/// Account-scoped analytics consent (CF-029).
///
/// A single value controls ALL optional analytics collection. The default is
/// `.denied`: no optional event may be collected until the account explicitly
/// grants consent. Persisted verbatim as its `rawValue`.
public enum AnalyticsConsent: String, Sendable, Codable, Equatable {
    /// Optional analytics is off. This is the default for every account.
    case denied
    /// The account has explicitly opted in to optional analytics.
    case granted
}

/// Which consent class a collected signal belongs to (mirrors the committed
/// privacy inventory).
public enum ConsentClass: String, Sendable, Codable, Equatable {
    /// Privacy-safe minimum diagnostics that may run without consent
    /// (crash reporting, API health). Never carry identifiers or content.
    case requiredDiagnostic = "required-diagnostic"
    /// Optional product analytics, gated behind explicit consent.
    case optionalAnalytics = "optional-analytics"
}

/// Durable, account-scoped store for the analytics consent decision.
///
/// Keyed by the opaque `AccountContext.storageNamespace` so account A's choice
/// never leaks into account B. An absent value reads as `.denied` (default OFF).
public protocol AnalyticsConsentStore: Sendable {
    func consent(forAccount namespace: String) -> AnalyticsConsent
    func setConsent(_ consent: AnalyticsConsent, forAccount namespace: String)
    /// The decision this account has recorded, or `nil` when it never recorded
    /// one. Distinct from ``consent(forAccount:)``, which reads an absent
    /// decision as `.denied`: "never asked" and "said no" both collect nothing,
    /// but only the first may be asked (OD-15's one post-onboarding prompt).
    func recordedConsent(forAccount namespace: String) -> AnalyticsConsent?
    /// Whether this account turned analytics off and the server has not yet
    /// confirmed it (V4-08). Survives a relaunch, so the opt-out keeps the
    /// device off and is re-sent until the account echoes `false`.
    func isOptOutPending(forAccount namespace: String) -> Bool
    /// Records (`true`) or clears (`false`) this account's pending opt-out.
    func setOptOutPending(_ pending: Bool, forAccount namespace: String)
}

/// `UserDefaults`-backed consent store. Stores only the enum `rawValue` under an
/// account-namespaced key — no identifier, token, or content is persisted.
///
/// `@unchecked Sendable` mirrors the repository's `SharedStateReader` pattern:
/// `UserDefaults` is documented thread-safe, and this type holds no additional
/// mutable state.
public struct UserDefaultsAnalyticsConsentStore: AnalyticsConsentStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private static let keyPrefix = "com.chapterflow.privacy.analyticsConsent."
    /// The pending opt-out (V4-08). Persistence's `AccountErasureRegistry`
    /// spells the same key and account erasure removes it.
    private static let pendingOptOutPrefix = "com.chapterflow.privacy.analyticsOptOutPending."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ namespace: String) -> String { Self.keyPrefix + namespace }

    public func consent(forAccount namespace: String) -> AnalyticsConsent {
        recordedConsent(forAccount: namespace) ?? .denied
    }

    /// A value under the key that this build cannot read is still a recorded
    /// decision — unknown is not "never asked" — and it reads as `.denied`, the
    /// only answer that collects nothing.
    public func recordedConsent(forAccount namespace: String) -> AnalyticsConsent? {
        guard let stored = defaults.object(forKey: key(namespace)) else { return nil }
        guard let raw = stored as? String, let value = AnalyticsConsent(rawValue: raw) else {
            return .denied
        }
        return value
    }

    public func setConsent(_ consent: AnalyticsConsent, forAccount namespace: String) {
        defaults.set(consent.rawValue, forKey: key(namespace))
    }

    /// Any value under the key is a pending opt-out, including one this build
    /// cannot read: unknown is not "nothing pending", and the answer that keeps
    /// the device off is the safe one.
    public func isOptOutPending(forAccount namespace: String) -> Bool {
        defaults.object(forKey: Self.pendingOptOutPrefix + namespace) != nil
    }

    /// A cleared opt-out leaves no key behind.
    public func setOptOutPending(_ pending: Bool, forAccount namespace: String) {
        if pending {
            defaults.set(true, forKey: Self.pendingOptOutPrefix + namespace)
        } else {
            defaults.removeObject(forKey: Self.pendingOptOutPrefix + namespace)
        }
    }
}

/// The authoritative privacy service (CF-029).
///
/// Owns the account-scoped consent persistence and configures the analytics
/// facade BEFORE any event is emitted. `applyConsent` is the single seam the
/// composition root uses to push the resolved consent into the analytics client
/// (`DefaultAnalyticsClient.setConsent`) at hydration and on every change.
///
/// The service is deliberately account-scoped: it is constructed with one
/// account's opaque `storageNamespace`, so a new sign-in constructs a new
/// service that reads that account's own decision (default `.denied`).
public final class PrivacySettingsService: Sendable {
    private let namespace: String
    private let store: any AnalyticsConsentStore
    private let applyConsent: @Sendable (AnalyticsConsent) async -> Void

    /// - Parameters:
    ///   - namespace: The account's opaque `AccountContext.storageNamespace`.
    ///   - store: Durable consent persistence (default: `UserDefaults`).
    ///   - applyConsent: Pushes the resolved consent into the analytics facade.
    ///     Defaults to a no-op so the model layer can be constructed and unit
    ///     tested before the composition root wires the live analytics client.
    public init(
        namespace: String,
        store: any AnalyticsConsentStore = UserDefaultsAnalyticsConsentStore(),
        applyConsent: @escaping @Sendable (AnalyticsConsent) async -> Void = { _ in }
    ) {
        self.namespace = namespace
        self.store = store
        self.applyConsent = applyConsent
    }

    /// The current persisted consent for this account (default `.denied`).
    public var currentConsent: AnalyticsConsent {
        store.consent(forAccount: namespace)
    }

    /// Whether optional analytics collection is currently permitted.
    public var isAnalyticsGranted: Bool { currentConsent == .granted }

    /// The decision this account has recorded, or `nil` when it has none (it was
    /// never asked and the server has never said). See
    /// ``AnalyticsConsentStore/recordedConsent(forAccount:)``.
    public var recordedConsent: AnalyticsConsent? {
        store.recordedConsent(forAccount: namespace)
    }

    /// Whether an opt-out this account made is still waiting for the server to
    /// confirm it (V4-08). Persisted per account namespace, so it survives a
    /// relaunch; SettingsFeature keeps the device off and re-sends it.
    public var analyticsOptOutPending: Bool {
        store.isOptOutPending(forAccount: namespace)
    }

    /// Records or clears this account's pending opt-out (V4-08).
    public func setAnalyticsOptOutPending(_ pending: Bool) {
        store.setOptOutPending(pending, forAccount: namespace)
    }

    /// Applies the persisted consent to the analytics facade before the first
    /// event. Call this at session start, prior to any `track`/`beacon`.
    public func hydrate() async {
        await applyConsent(currentConsent)
    }

    /// Persists a new consent decision and applies it to the analytics facade.
    /// Setting `.denied` causes the facade to drop and discard any queued events.
    public func setAnalyticsConsent(_ consent: AnalyticsConsent) async {
        store.setConsent(consent, forAccount: namespace)
        await applyConsent(consent)
    }
}
