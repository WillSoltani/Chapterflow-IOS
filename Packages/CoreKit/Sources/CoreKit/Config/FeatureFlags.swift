import SwiftUI

/// The remote kill switches served by `GET /book/config/ios` (OD-19).
///
/// Ops sets the deployed Lambda env `IOS_FEATURE_FLAGS` to a JSON object of
/// key-to-boolean pairs; the route serves it as `featureFlags`
/// (`config/ios/config-core.ts:37-38`, `:81-104`). Every surface named here
/// ships (OD-07, OD-08, OD-09, OD-11), so a switch can only turn one off,
/// except `shop`, which has three states:
///
/// - key absent or `true`: the surface behaves as it always did, except that
///   only an explicit `true` draws the `shop` cosmetics section, which sells
///   items nothing on iOS applies (OD-35);
/// - key explicitly `false`: no entry point to it is drawn (for `shop`, the
///   Insight Points row);
/// - no config ever held (`served == nil`): every surface is on, and `shop`
///   shows the Insight Points row with balance and ledger only.
///
/// The keys are listed for ops in `docs/ios/REMOTE-KILL-SWITCHES.md`. Each key
/// string is written exactly once in code, here. A value, not a model: the app
/// shell derives it from the config it holds (`RemoteKillSwitches` in
/// AppFeature) and hands it to feature views through ``EnvironmentValues/featureFlags``.
public struct FeatureFlags: Equatable, Sendable {

    /// The remotely killable surfaces. Every case has a production reader
    /// (`FeatureFlagsTests.everyFeatureFlagCaseHasAProductionReader`).
    public enum Flag: String, CaseIterable, Sendable {
        /// Ask the Book, Ask history included (Book Detail and reader entries).
        case aiTutor = "ai_tutor"
        /// Reading partners: the Profile entry, partner links, the pair-accept
        /// link and the partner profiles reached from them.
        case social = "social"
        /// Audio narration: every Listen control.
        case audioNarration = "audio_narration"
        /// Insight Points and its cosmetics shop, in three states: explicit
        /// `false` removes the Insight Points row; only an explicit `true`
        /// draws the cosmetics section, which sells items nothing on iOS
        /// applies (OD-35); key absent or no config held shows the row with
        /// balance and ledger only.
        case shop = "shop"

        /// The value when the served flags do not name this key: on.
        public var defaultValue: Bool { true }
    }

    /// The value of every known flag when nothing overrides it.
    public static let builtInDefaults: [String: Bool] = Dictionary(
        uniqueKeysWithValues: Flag.allCases.map { ($0.rawValue, $0.defaultValue) }
    )

    /// The served `featureFlags`, exactly as decoded, or `nil` when the app
    /// holds no config at all. Keys no case names are kept and never read.
    public let served: [String: Bool]?

    public init(served: [String: Bool]? = nil) {
        self.served = served
    }

    /// Whether `flag`'s surface is offered: the served value when the key is
    /// present, otherwise the case's default (on).
    public func isEnabled(_ flag: Flag) -> Bool {
        served?[flag.rawValue] ?? flag.defaultValue
    }
}

// MARK: - Environment

private struct FeatureFlagsKey: EnvironmentKey {
    /// Everything on: a view outside the app shell (a preview, a test host)
    /// behaves as if no config was ever fetched.
    static let defaultValue = FeatureFlags()
}

public extension EnvironmentValues {
    /// The served kill switches, set once at the app's ready root. Feature
    /// views read it to decide whether to draw an entry point.
    var featureFlags: FeatureFlags {
        get { self[FeatureFlagsKey.self] }
        set { self[FeatureFlagsKey.self] = newValue }
    }
}
