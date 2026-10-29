import Foundation

/// Durable, per-account record of whether the account agreed to send content to
/// ChapterFlow's third-party AI processor (Anthropic) — NL-app-store-submission-07.
///
/// Every AI request path that sends user text off the device (Ask-the-Book today;
/// reflection feedback once it is drawn) checks this first and sends nothing until
/// the account has agreed to the disclosure it was shown.
///
/// - Default denied: an account that never agreed reads `false`.
/// - Per account: keyed by the account's opaque `AccountContext.storageNamespace`,
///   so account B never reads account A's decision. An empty namespace is never
///   granted and never written, so no shared key can exist.
/// - Durable: a new store over the same `UserDefaults` suite (a relaunch) reads the
///   decision back.
/// - Versioned: the decision is recorded against ``AIProcessingConsent/disclosureVersion``.
///   Raising that version (a materially changed disclosure) asks every account again.
///
/// The key lives under the `account.<namespace>.` prefix, which
/// `Persistence`'s `AccountDefaultsPurge.accountKeys` (`AccountErasure.swift`) sweeps
/// on account erasure, so a deleted account's decision does not outlive it. It
/// stores only an integer version: no identifier, token or content.
///
/// It holds the suite's NAME, not a `UserDefaults` handle (which is not `Sendable`),
/// so the value is plainly `Sendable` without an escape hatch.
public struct AIProcessingConsent: Sendable, Equatable {
    private let suiteName: String?

    /// The version of the AI-processing disclosure the app presents today.
    public static let disclosureVersion = 1

    /// - Parameter suiteName: the `UserDefaults` suite to persist in. `nil`
    ///   (production) is `.standard`, which the account-erasure sweep covers.
    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    /// The `UserDefaults` key holding `namespace`'s decision.
    static func key(forAccount namespace: String) -> String {
        "account.\(namespace).aiProcessingConsent.disclosureVersion"
    }

    /// Whether the account agreed to the current disclosure. Default `false`.
    public func isGranted(forAccount namespace: String) -> Bool {
        guard !namespace.isEmpty else { return false }
        return defaults.integer(forKey: Self.key(forAccount: namespace)) >= Self.disclosureVersion
    }

    /// Records that the account agreed to the current disclosure.
    /// Does nothing for an empty namespace.
    public func grant(forAccount namespace: String) {
        guard !namespace.isEmpty else { return }
        defaults.set(Self.disclosureVersion, forKey: Self.key(forAccount: namespace))
    }

    /// The value a withdrawal records: below every disclosure version, so it
    /// never grants.
    static let withdrawnVersion = 0

    /// Withdraws the account's agreement; the next AI request asks again (V2-13).
    ///
    /// It clears the VALUE, never the key (OWNER_DECISIONS §L): the key stays
    /// under the `account.<namespace>.` prefix the account-erasure sweep removes,
    /// holding ``withdrawnVersion``, which ``isGranted(forAccount:)`` reads exactly
    /// as it reads an account that never agreed.
    public func withdraw(forAccount namespace: String) {
        guard !namespace.isEmpty else { return }
        defaults.set(Self.withdrawnVersion, forKey: Self.key(forAccount: namespace))
    }
}
