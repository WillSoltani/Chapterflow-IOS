import CoreKit
import Foundation

/// Composition seam that connects the account's *persisted* analytics consent
/// (CF-029 / PRIV-02) to the *live* analytics facade (WP-WIRE-02).
///
/// Two gaps existed before this seam:
///
/// 1. `SessionPrivateGraph` built the durable analytics client with no consent
///    argument, so `makeDurable`'s default (`.denied`) always won — a reader who
///    had opted in during a previous session silently started collecting nothing.
/// 2. `SettingsModel` fell back to a `PrivacySettingsService` with the default
///    no-op `applyConsent`, so flipping the consent toggle persisted the decision
///    but never reached `DefaultAnalyticsClient.setConsent`.
///
/// `make(...)` closes both: it reads the account-scoped persisted consent from a
/// single shared `store`, hydrates the freshly built client with it at
/// construction, and hands back a `PrivacySettingsService` whose `applyConsent`
/// drives that same client. Because the store is keyed by `storageNamespace`,
/// account B starts from B's own decision (default `.denied`) and A's grant can
/// never leak across a sign-out/in.
enum AccountAnalyticsComposition {

    /// The account-owned analytics client plus the privacy service that governs
    /// its consent. Both are wired to the same persisted store.
    struct Wiring {
        let analytics: DefaultAnalyticsClient
        let privacyService: PrivacySettingsService
    }

    /// Builds the wired pair.
    ///
    /// - Parameters:
    ///   - storageNamespace: The account's opaque `AccountContext.storageNamespace`.
    ///   - store: Durable, account-scoped consent persistence (shared by both the
    ///     hydration read and the toggle write, so they never disagree).
    ///   - makeClient: Builds the analytics client for a *resolved* initial
    ///     consent. Production passes the disk-backed `makeDurable`; tests pass an
    ///     in-memory client so the same wiring is observable without touching disk.
    ///     The resolved consent is the single hydration point — the client is born
    ///     with the account's persisted decision, never the bare `.denied` default.
    static func make(
        storageNamespace: String,
        store: any AnalyticsConsentStore,
        makeClient: (AnalyticsConsent) throws -> DefaultAnalyticsClient
    ) rethrows -> Wiring {
        let persistedConsent = store.consent(forAccount: storageNamespace)
        let analytics = try makeClient(persistedConsent)
        let privacyService = PrivacySettingsService(
            namespace: storageNamespace,
            store: store,
            applyConsent: { [analytics] consent in
                await analytics.setConsent(consent)
            }
        )
        return Wiring(analytics: analytics, privacyService: privacyService)
    }
}
