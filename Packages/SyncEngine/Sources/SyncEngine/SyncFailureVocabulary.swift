import Foundation

// MARK: - Sync failure vocabulary (CL-079)

/// Every code the sync engine can leave in ``SyncStatus/lastError`` or on a held
/// outbox row: the `sync.failure.*` failure codes and the `sync.quarantine.*`
/// reasons.
///
/// Public so a surface that shows sync state can give each code a sentence and
/// never put the code itself on screen or in VoiceOver (CL-079). Additive only:
/// nothing in the engine reads this list, so its behaviour cannot change.
///
/// ``failureCodes`` names each failure case explicitly. The enum is declared in
/// `SyncEngine.swift`, and `CaseIterable` can only be synthesized in the file
/// that declares it. Its completeness is pinned by a source scan
/// (`SettingsRenderGuardTests.failureVocabularyListsEverySyncFailureLiteral`)
/// over every `"sync.failure.` literal in this package's sources: a case added
/// there turns that test red until it is listed here and given a sentence in
/// `SettingsFeature/SyncFailureCopy.swift`.
///
/// ``quarantineCodes`` is complete by construction (`CaseIterable`, declared in
/// place in `SyncDispatch.swift`).
public enum SyncFailureVocabulary {

    /// The `sync.failure.*` codes, one per failure case.
    public static let failureCodes: [String] = [
        MutationFailureCode.authentication,
        MutationFailureCode.verifierUnavailable,
        MutationFailureCode.rateLimited,
        MutationFailureCode.forbidden,
        MutationFailureCode.offline,
        MutationFailureCode.invalidInput,
        MutationFailureCode.notFound,
        MutationFailureCode.server,
        MutationFailureCode.responseDecoding,
        MutationFailureCode.unknown,
        MutationFailureCode.localAuthUnavailable,
        MutationFailureCode.deadlineExceeded,
        MutationFailureCode.idempotencyInProgress
    ].map(\.rawValue)

    /// The `sync.quarantine.*` codes, one per quarantine reason.
    public static let quarantineCodes: [String] = MutationQuarantineReason.allCases.map(\.safeCode)

    /// Every code, failure codes first.
    public static var allCodes: [String] { failureCodes + quarantineCodes }
}
