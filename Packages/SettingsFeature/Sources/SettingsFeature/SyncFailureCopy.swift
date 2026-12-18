import Foundation
import SyncEngine

// MARK: - Sync failure copy (CL-079)

/// The sentence the Settings sync row shows, and speaks, for a sync code.
///
/// The engine records internal codes (`sync.failure.offline`,
/// `sync.quarantine.terminal_retry_exhausted`, …). They belong in logs, never on
/// screen or in VoiceOver. Every code in ``SyncFailureVocabulary/allCodes`` has
/// its own entry in ``knownSentence(for:)``; any other string, and no code at
/// all, reads as the one ``generic`` sentence.
///
/// No sentence promises a retry or a result: a failure says what stopped, and a
/// held change says it is still on this device, which the outbox guarantees
/// (rows are held, never deleted).
///
/// A code added to the vocabulary must get a case here too:
/// `SettingsRenderGuardTests.noSyncFailureCodeRendersOrSpeaksVerbatim` fails for
/// any listed code that falls through to the generic sentence.
enum SyncFailureCopy {

    /// The sentence for `code`: its own sentence when the code is known, the
    /// generic one otherwise.
    static func sentence(for code: String?) -> String {
        guard let code, let sentence = knownSentence(for: code) else { return generic }
        return sentence
    }

    /// The sentence for an unknown code, or for a failure with no code.
    static var generic: String {
        String(localized: "Sync couldn't finish. Your changes are still on this device.")
    }

    static func knownSentence(for code: String) -> String? {
        failureSentence(for: code) ?? quarantineSentence(for: code)
    }

    /// Failure codes (`MutationFailureCode`, listed in
    /// ``SyncFailureVocabulary/failureCodes``).
    private static func failureSentence(for code: String) -> String? {
        switch code {
        case "sync.failure.authentication":
            return String(localized: "Sign in again to finish syncing. Your changes are still on this device.")
        case "sync.failure.verifier_unavailable":
            return String(localized: "Sync couldn't verify this device right now.")
        case "sync.failure.rate_limited":
            return String(localized: "Sync paused because of too many requests.")
        case "sync.failure.forbidden":
            return String(localized: "The server refused a change for this account.")
        case "sync.failure.offline":
            return String(localized: "You're offline. Your changes are still on this device.")
        case "sync.failure.invalid_input":
            return String(localized: "The server didn't accept a change.")
        case "sync.failure.not_found":
            return String(localized: "A change refers to something the server no longer has.")
        case "sync.failure.server":
            return String(localized: "The server had a problem with a change.")
        case "sync.failure.response_decoding":
            return String(localized: "The server's reply couldn't be read.")
        case "sync.failure.unknown":
            return generic
        case "sync.failure.local_auth_unavailable":
            return String(localized: "Saved changes are waiting until ChapterFlow can use the sign-in saved on this device.")
        case "sync.failure.deadline_exceeded":
            return String(localized: "This change took too long to send. It is still on this device.")
        case "sync.failure.idempotency_in_progress":
            return String(localized: "The server is still working on a change. It is still on this device.")
        default:
            return nil
        }
    }

    /// Quarantine reasons (`MutationQuarantineReason.safeCode`, listed in
    /// ``SyncFailureVocabulary/quarantineCodes``).
    private static func quarantineSentence(for code: String) -> String? {
        switch code {
        case "sync.quarantine.unknown_kind",
             "sync.quarantine.malformed_payload",
             "sync.quarantine.missing_required_field",
             "sync.quarantine.unsupported_payload_version":
            return String(localized: "A change couldn't be read, so it is held on this device.")
        case "sync.quarantine.ambiguous_local_duplicate":
            return String(localized: "A possible duplicate change is held on this device.")
        case "sync.quarantine.terminal_retry_exhausted":
            return String(localized: "A change failed too many times, so it is held on this device.")
        case "sync.quarantine.unrepresentable_on_deployed_contract":
            return String(localized: "A change can't be sent yet, so it is held on this device.")
        default:
            return nil
        }
    }
}
