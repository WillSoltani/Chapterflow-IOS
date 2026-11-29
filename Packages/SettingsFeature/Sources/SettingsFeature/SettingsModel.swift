import Foundation
import Observation
import AuthKit
import CoreKit
import Persistence

// MARK: - SettingsModel

/// Drives the Settings tab.
///
/// Responsibilities:
/// - Load reading preferences from `settings.reading` into `AppPreferences`
///   (writes go through the durable reading-settings journal).
/// - Run the account's analytics consent loop (OD-15,
///   `SettingsModel+AnalyticsConsent.swift`).
/// - Surface the user's email from the stored id_token JWT.
/// - Report download usage through the account-scoped download provider.
/// - Write the data export to an account-owned file and share it
///   (`SettingsModel+Export.swift`).
/// - Run the account lifecycle: deactivation (reversible, erases nothing) and
///   deletion (server first, then a complete local purge). Both live in
///   `SettingsModel+AccountDeletion.swift`.
@Observable
@MainActor
public final class SettingsModel {

    // MARK: - Dependencies

    let repository: any SettingsRepository
    let preferences: AppPreferences
    let onSignOut: () async -> Void
    let workPermit: SessionWorkPermit
    private let readingSettingsJournal: any ReadingSettingsJournaling

    /// The local half of account deletion. Absent means this model cannot erase
    /// anything, and the delete flow reports an uncleared device rather than
    /// claiming one it never touched.
    @ObservationIgnored let accountErasure: (any AccountErasing)?

    /// Carries a confirmed lifecycle outcome across the sign-out boundary to the
    /// signed-out entry surface.
    @ObservationIgnored let lifecycleNoticeStore: any AccountLifecycleNoticeStoring

    /// The device-level record of a purge a confirmed deletion still owes.
    ///
    /// Written before the first local removal and settled only by a receipt that
    /// measured the device clear, so a purge interrupted by a process death or a
    /// store that refused is completed on a later launch instead of leaving a
    /// deleted account's data behind with nothing left that knows about it.
    @ObservationIgnored let purgeDebtStore: any AccountPurgeDebtStoring

    /// Ends the session for an account the server has DELETED.
    ///
    /// Separate from ``onSignOut`` because the two are not the same instruction.
    /// An ordinary sign-out is reversible: when the provider's local sign-out
    /// fails, the composition root deliberately hands the session back. A
    /// deleted account has nothing to hand back to — it is gone whether or not
    /// Cognito cleared its local session — so this closure ends the session
    /// unconditionally. Falls back to ``onSignOut`` when a call site has not
    /// wired the stronger teardown, so the flow still signs out.
    @ObservationIgnored let onAccountDeleted: () async -> Void

    /// In-session re-authentication for THIS account (STEPUP, OD-13). A delete
    /// the server refuses with `reauth_required` confirms who the reader is in
    /// the delete sheet, then is sent once more. `nil` leaves such a delete
    /// blocked, as before.
    @ObservationIgnored public let accountStepUp: AccountStepUp?

    /// Ends the session for an account the server has DEACTIVATED (DEACTIVATE,
    /// CL-028): a teardown that sends nothing more for the account and never
    /// resumes it. Not ``onSignOut``: an ordinary sign-out quiesces the scope,
    /// which unregisters the device through a route that reactivates the
    /// account, and resumes it when the local sign-out fails. Falls back to
    /// ``onSignOut`` only where a call site has not wired it (previews, tests).
    @ObservationIgnored let onAccountDeactivated: () async -> Void

    /// Stops this account's background writers — the sync drain above all — and
    /// waits for them. Runs between the server's confirmation and the local
    /// purge, so nothing can post for a deleted account or write rows back into
    /// a store the purge has already swept.
    @ObservationIgnored let accountWorkQuiesce: any AccountWorkQuiescing

    /// Authoritative, account-scoped analytics-consent service (CF-029). Owns the
    /// persisted consent decision (default OFF) for this account and, once the
    /// composition root wires `applyConsent`, configures the analytics facade.
    @ObservationIgnored let privacyService: PrivacySettingsService

    /// The OD-09 AI-processing consent Ask the Book checks before it sends
    /// anything (V2-13 withdraws it from Settings).
    @ObservationIgnored let aiProcessingConsent: AIProcessingConsent

    // MARK: - Async state

    public private(set) var isLoading = false
    public internal(set) var error: AppError?

    // MARK: - Export (CR2-…-12, `SettingsModel+Export.swift`)

    /// The export written to disk and ready to share, or `nil`. Set only once
    /// the bytes are in the file; cleared, and the file removed, when the share
    /// sheet closes (or when this model is released with its session scope).
    public internal(set) var exportFile: SettingsExportFile?

    /// Why the last export could not be shared, rendered in the Data section.
    public internal(set) var exportFailure: SettingsExportFailure?

    /// The `accounts` root an export file is written under
    /// (`<root>/<storage namespace>/Export`). `nil` resolves the production
    /// root; tests pass a temporary one.
    @ObservationIgnored let exportAccountsRoot: URL?

    /// The export file this model wrote and has not removed yet; removed when
    /// the model goes away with its session scope.
    @ObservationIgnored let exportCustody = SettingsExportCustody()

    // MARK: - Danger zone

    public var showDeactivateConfirm = false
    public var showDeleteConfirm = false
    public internal(set) var isDangerousOperationInProgress = false

    /// Where the delete flow actually is. Nothing else may imply a deletion.
    public internal(set) var deletionStage: AccountDeletionStage = .idle

    /// What the user is about to lose, measured before they confirm. `nil` until
    /// ``prepareDeletion()`` has run.
    public internal(set) var deletionDisclosure: AccountDeletionDisclosure?

    // MARK: - Downloads (new SwiftData-backed)

    /// Optional download-info provider (DownloadManager from LibraryFeature).
    /// When nil, download inventory remains unavailable. Accountless legacy
    /// storage is intentionally neither scanned nor mutated in this lifecycle.
    public let downloadInfoProvider: (any DownloadInfoProviding)?
    public let accountContext: AccountContext

    /// What the Downloads row can say: measured, not yet read, or unreadable
    /// (CL-089). Never "0 bytes" for a read that did not happen.
    public private(set) var downloadsInventory: DownloadsInventory = .unread

    // MARK: - Legacy App Lock preference (WP-LOCK-01)

    /// Deletes the defaults flag left behind by the App Lock control that
    /// shipped without an App Lock.
    ///
    /// The control persisted a boolean and nothing in the app ever gated on it,
    /// so the protection a reader switched on never existed (owner decision
    /// D2-APP-LOCK removes the control; a real App Lock is post-launch — see
    /// `docs/ios/SECURITY-PRIVACY-AUDIT.md` §9).
    ///
    /// The byte is deleted rather than left inert for two reasons. It records a
    /// consent the app never honoured, so it is evidence of nothing and must not
    /// be inherited by a future feature as if it were a decision. And
    /// `AuthKit.AppLockManager` — never instantiated, routed for removal in §9 —
    /// still reads this exact key: a stale `true` plus any future wiring of that
    /// class is a lock nobody can turn off, because the control that set it is
    /// gone.
    ///
    /// Called from `init`, which the composition root runs once per authenticated
    /// session scope, so this is a live production path and not a migration API
    /// nothing calls (AGENTS §3). `removeObject` is a no-op when the key is
    /// absent, which is every install but the ones this exists for.
    static func purgeLegacyAppLockPreference(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: "appLockEnabled")
    }

    // MARK: - Analytics consent (CR2-…-09, OD-15)
    //
    // The loop itself lives in `SettingsModel+AnalyticsConsent.swift`; stored
    // state has to live here.

    /// The account's opt-in as the server last confirmed it (an echoed PATCH or a
    /// load). Starts from this account's recorded decision, which is only ever
    /// `granted` after a server confirmation. The Settings toggle shows this
    /// value, never the one a change in flight is aiming at — and only once
    /// ``analyticsParticipationKnown`` says a server value backs it.
    public internal(set) var analyticsParticipationConfirmed: Bool

    /// Whether this model has a server value for the opt-in: a read that
    /// answered (`true`, `false` or absent) or an echoed PATCH. Until then
    /// (a new device, a failed or unreadable read) Settings shows the opt-in as
    /// unknown, never Off and never On (V4-08).
    public internal(set) var analyticsParticipationKnown = false

    /// An opt-out this device could not confirm was already pending when the
    /// model was built (the app was relaunched with it unsaved), so every load
    /// re-sends `false` until the server echoes it (V4-08). An opt-out that
    /// fails in this model's lifetime keeps its Try Again on screen instead.
    @ObservationIgnored var retriesPendingOptOutOnLoad = false

    /// The value a consent change in flight is trying to reach, or `nil`.
    public internal(set) var analyticsConsentPendingTarget: Bool?

    /// Why the last consent change did not reach the account, if it did not.
    public internal(set) var analyticsConsentIssue: AnalyticsConsentIssue?

    // MARK: - AI processing consent (V2-13)

    /// Whether this account has agreed to the current AI-processing disclosure,
    /// read from the store (at init, on every load and after a withdrawal).
    public internal(set) var aiProcessingConsentGranted: Bool

    /// Set once a withdrawal was read back as not granted, so Settings can say
    /// what happens next.
    public internal(set) var aiProcessingConsentWithdrawn = false

    // MARK: - Debounce

    @ObservationIgnored private var patchTask: Task<Void, Never>?

    // MARK: - Init

    public init(
        repository: any SettingsRepository,
        preferences: AppPreferences,
        onSignOut: @escaping () async -> Void,
        downloadInfoProvider: (any DownloadInfoProviding)? = nil,
        accountContext: AccountContext,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        readingSettingsJournal: any ReadingSettingsJournaling = NoopReadingSettingsJournal(),
        privacyService: PrivacySettingsService? = nil,
        accountErasure: (any AccountErasing)? = nil,
        lifecycleNoticeStore: any AccountLifecycleNoticeStoring = NoopAccountLifecycleNoticeStore(),
        accountWorkQuiesce: any AccountWorkQuiescing = NoopAccountWorkQuiescing(),
        purgeDebtStore: any AccountPurgeDebtStoring = NoopAccountPurgeDebtStore(),
        onAccountDeleted: (() async -> Void)? = nil,
        accountStepUp: AccountStepUp? = nil,
        onAccountDeactivated: (() async -> Void)? = nil,
        aiProcessingConsent: AIProcessingConsent = AIProcessingConsent(),
        exportAccountsRoot: URL? = nil
    ) {
        self.repository = repository
        self.preferences = preferences
        self.onSignOut = onSignOut
        self.downloadInfoProvider = downloadInfoProvider
        self.accountContext = accountContext
        self.workPermit = workPermit
        self.readingSettingsJournal = readingSettingsJournal
        self.accountErasure = accountErasure
        self.lifecycleNoticeStore = lifecycleNoticeStore
        self.accountWorkQuiesce = accountWorkQuiesce
        self.purgeDebtStore = purgeDebtStore
        self.onAccountDeleted = onAccountDeleted ?? onSignOut
        self.accountStepUp = accountStepUp
        self.onAccountDeactivated = onAccountDeactivated ?? onSignOut
        // Default to an account-scoped service that persists the consent decision
        // for this account (default OFF). Wiring `applyConsent` into the live
        // analytics facade is owned by the composition root (see WP finding).
        let privacyService = privacyService
            ?? PrivacySettingsService(namespace: accountContext.storageNamespace)
        self.privacyService = privacyService
        self.analyticsParticipationConfirmed = privacyService.isAnalyticsGranted
        self.aiProcessingConsent = aiProcessingConsent
        self.aiProcessingConsentGranted = aiProcessingConsent.isGranted(forAccount: accountContext.storageNamespace)
        self.exportAccountsRoot = exportAccountsRoot
        if privacyService.analyticsOptOutPending {
            // The device stopped collecting before the PATCH left, and the
            // account never confirmed `false`: say so again, and retry it.
            self.analyticsConsentIssue = .optOutNotSaved
            self.retriesPendingOptOutOnLoad = true
        }
        Self.purgeLegacyAppLockPreference()
        // An export a closed share sheet did not get to remove goes when this
        // model is released (below), and one the process did not live to remove
        // goes at the next launch (`SettingsExportLaunchSweep`, off the main
        // actor). Building the model reads no directory.
    }

    /// The session scope that owns this model ended (the composition root
    /// builds one per signed-in scope and releases it at teardown): an export
    /// this account wrote and nobody closed is removed now, not left on disk
    /// until a later launch.
    deinit {
        exportCustody.removeHeld()
    }

    // MARK: - Lifecycle

    /// Loads the account's settings document: the reading preferences under
    /// `settings.reading` go into `AppPreferences`, and the server's analytics
    /// opt-in replaces the recorded decision (invariant 5). A failed read
    /// changes neither. Re-sends an analytics opt-out a relaunch found unsaved
    /// (V4-08). Also refreshes the downloads inventory and the AI-processing
    /// consent state.
    public func load() async {
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            isLoading = true
            error = nil
        }
        defer {
            try? workPermit.commit(ticket) {
                isLoading = false
            }
        }
        try? workPermit.commit(ticket) {
            aiProcessingConsentGranted = aiProcessingConsent.isGranted(forAccount: accountContext.storageNamespace)
        }
        await loadAccountSettings(ticket: ticket)
        await retryPendingAnalyticsOptOut()
        await loadDownloads(ticket: ticket)
    }

    private func loadAccountSettings(ticket: UInt64) async {
        let snapshot: AccountSettingsSnapshot
        do {
            snapshot = try await repository.getAccountSettings()
        } catch {
            // Non-fatal, and it changes nothing: local prefs and the recorded
            // consent decision stay exactly as they were (cancellation included).
            return
        }
        applyReadingSettings(snapshot.reading, ticket: ticket)
        await reconcileAnalyticsParticipation(snapshot.analyticsParticipation, ticket: ticket)
    }

    /// Only a value the server holds under `settings.reading` replaces a local
    /// preference; a key it does not hold leaves the preference unchanged.
    private func applyReadingSettings(_ reading: UserReadingSettings?, ticket: UInt64) {
        guard let remote = reading else { return }
        try? workPermit.commit(ticket) {
            if let raw = remote.defaultDepth, let v = DepthVariant(rawValue: raw) {
                preferences.depthVariant = v
            }
            if let raw = remote.readingTone, let t = ReadingTone(rawValue: raw) {
                preferences.readingTone = t
            }
            if let scale = remote.fontScale {
                preferences.readerFontScale = max(0.8, min(1.8, scale))
            }
            if let speed = remote.audioSpeed {
                preferences.audioSpeed = max(0.5, min(3.0, speed))
            }
        }
    }

    // MARK: - Reading preference write-through

    /// Called whenever a reading preference changes. Immediately updates
    /// `AppPreferences` (write-through) then debounces a server PATCH.
    public func readingPreferencesDidChange() {
        patchTask?.cancel()
        guard let ticket = try? workPermit.begin() else { return }
        patchTask = Task { [weak self] in
            guard let self else { return }
            // 800 ms debounce — accumulates rapid picker changes.
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard !Task.isCancelled else { return }
            guard (try? self.workPermit.validate(ticket)) != nil else { return }
            await self.enqueueReadingSettingsWrite()
        }
    }

    /// Builds the current reading-settings snapshot and records it as a durable,
    /// retryable outbox write via the injected journal seam. Extracted from the
    /// debounced wrapper so the write path is testable without the debounce timer.
    ///
    /// This replaces the previous fire-and-forget `try? await repository.patch…`
    /// whose failure was silently discarded (no journal row, no failed state); the
    /// SyncEngine now drains the queued mutation and retries a failed PATCH later.
    func enqueueReadingSettingsWrite() async {
        let patch = UserReadingSettings(
            defaultDepth: preferences.depthVariant.rawValue,
            readingTone: preferences.readingTone.rawValue,
            fontScale: preferences.readerFontScale,
            audioSpeed: preferences.audioSpeed
        )
        await readingSettingsJournal.enqueueReadingSettings(
            patch,
            userId: accountContext.accountID
        )
    }

    // MARK: - Downloads

    /// One inventory pass (budget P-3): the rows and their sum describe the
    /// same moment. No provider, a paused manager or a store that threw is
    /// `unavailable` — unknown, never "no downloads" (CL-089).
    ///
    /// This model only reports usage. Deleting downloads is the Downloads
    /// screen's (`DownloadsSettingsModel`), which re-reads after every delete.
    private func loadDownloads(ticket: UInt64) async {
        guard let provider = downloadInfoProvider else {
            try? workPermit.commit(ticket) { downloadsInventory = .unavailable }
            return
        }
        let reading = await provider.readStoredDownloads(userId: accountContext.accountID)
        try? workPermit.commit(ticket) { downloadsInventory = DownloadsInventory(reading) }
    }

    /// The "Try Again" of the Downloads row's unreadable state.
    public func reloadDownloads() async {
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) { downloadsInventory = .unread }
        await loadDownloads(ticket: ticket)
    }

    // MARK: - Sign out

    public func signOut() async {
        await onSignOut()
    }
}
