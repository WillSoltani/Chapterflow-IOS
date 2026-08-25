import Foundation
import Observation
import AuthKit
import CoreKit
import Persistence

// MARK: - Downloaded file summary

/// Metadata for a single downloaded book blob on disk.
public struct DownloadedFile: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let byteCount: Int64
    public let url: URL
    /// Whether the whole book is on the device. A partial transfer is listed
    /// because its bytes are counted in the total the screen reports, and the
    /// user needs a control that reclaims them.
    public let isComplete: Bool

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

// MARK: - SettingsModel

/// Drives the Settings tab.
///
/// Responsibilities:
/// - Load and write-through reading preferences (server + `AppPreferences`).
/// - Surface the user's email from the stored id_token JWT.
/// - Enumerate downloaded books from the local `FileStore`.
/// - Trigger data export and present a share sheet.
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

    /// Stops this account's background writers — the sync drain above all — and
    /// waits for them. Runs between the server's confirmation and the local
    /// purge, so nothing can post for a deleted account or write rows back into
    /// a store the purge has already swept.
    @ObservationIgnored let accountWorkQuiesce: any AccountWorkQuiescing

    /// Authoritative, account-scoped analytics-consent service (CF-029). Owns the
    /// persisted consent decision (default OFF) for this account and, once the
    /// composition root wires `applyConsent`, configures the analytics facade.
    @ObservationIgnored private let privacyService: PrivacySettingsService

    // MARK: - Async state

    public private(set) var isLoading = false
    public internal(set) var error: AppError?

    // MARK: - Export

    public private(set) var exportData: Data?
    public var showShareSheet = false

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

    public private(set) var downloadedFiles: [DownloadedFile] = []
    public private(set) var totalDownloadBytes: Int64 = 0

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

    // MARK: - Analytics consent (CF-029)

    /// Whether the account has opted in to optional analytics. Default OFF.
    ///
    /// Model API for a Privacy Settings consent toggle. The setter persists the
    /// account-scoped decision immediately; the visible toggle and the live
    /// composition-root wiring that connects this to the running analytics
    /// client are tracked as WP findings (no new screen is built here).
    public var analyticsConsentEnabled: Bool {
        get { privacyService.isAnalyticsGranted }
        set {
            let consent: AnalyticsConsent = newValue ? .granted : .denied
            Task { [privacyService] in await privacyService.setAnalyticsConsent(consent) }
        }
    }

    /// Awaitable form of the consent setter for deterministic call sites/tests.
    public func setAnalyticsConsent(_ enabled: Bool) async {
        await privacyService.setAnalyticsConsent(enabled ? .granted : .denied)
    }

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
        onAccountDeleted: (() async -> Void)? = nil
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
        // Default to an account-scoped service that persists the consent decision
        // for this account (default OFF). Wiring `applyConsent` into the live
        // analytics facade is owned by the composition root (see WP finding).
        self.privacyService = privacyService
            ?? PrivacySettingsService(namespace: accountContext.storageNamespace)
        Self.purgeLegacyAppLockPreference()
    }

    // MARK: - Lifecycle

    /// Loads server reading settings and syncs them into `AppPreferences`.
    /// Also refreshes the downloads inventory.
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
        await loadReadingSettings(ticket: ticket)
        await loadDownloads(ticket: ticket)
    }

    private func loadReadingSettings(ticket: UInt64) async {
        do {
            guard let remote = try await repository.getReadingSettings() else { return }
            try workPermit.commit(ticket) {
                // Sync remote values into local preferences (server is authoritative on first load).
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
        } catch is CancellationError {
            return
        } catch {
            // Non-fatal: local prefs remain valid if the server call fails.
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

    private func loadDownloads(ticket: UInt64) async {
        guard let provider = downloadInfoProvider else {
            try? workPermit.commit(ticket) {
                downloadedFiles = []
                totalDownloadBytes = 0
            }
            return
        }

        let accountID = accountContext.accountID
        // Everything holding bytes, so the list and the total describe the same
        // storage: a partial transfer the list omitted would be storage the
        // screen reports and no row here can free.
        //
        // One inventory pass. Each pass re-derives every download record from
        // disk (~40 ms for 12 books × 30 segments), and the total is exactly the
        // sum of these rows — a record is excluded only when it owns no bytes.
        // A second pass bought nothing and let the list and the total come from
        // two different moments (WP-PERF-01).
        let books = await provider.storedDownloads(userId: accountID)
        let total = books.reduce(Int64(0)) { $0 + $1.totalBytes }
        try? workPermit.commit(ticket) {
            downloadedFiles = books.map {
                DownloadedFile(
                    id: $0.bookId,
                    displayName: $0.title,
                    byteCount: $0.totalBytes,
                    url: URL(filePath: $0.bookId),   // URL not used for deletion; provider handles it
                    isComplete: $0.isComplete
                )
            }.sorted { $0.displayName < $1.displayName }
            totalDownloadBytes = total
        }
    }

    /// Deletes a single downloaded book through the account-scoped provider.
    public func deleteDownload(_ file: DownloadedFile) {
        guard let provider = downloadInfoProvider else { return }
        guard let ticket = try? workPermit.begin() else { return }
        let bookID = file.id
        let accountID = accountContext.accountID
        Task {
            try? await provider.deleteBookDownload(bookId: bookID, userId: accountID)
            let total = await provider.totalUsedBytes(userId: accountID)
            try? workPermit.commit(ticket) {
                downloadedFiles.removeAll { $0.id == bookID }
                totalDownloadBytes = total
            }
        }
    }

    /// Deletes all downloaded books.
    public func deleteAllDownloads() {
        guard let provider = downloadInfoProvider else { return }
        guard let ticket = try? workPermit.begin() else { return }
        let accountID = accountContext.accountID
        Task {
            try? await provider.deleteAllBookDownloads(userId: accountID)
            try? workPermit.commit(ticket) {
                downloadedFiles = []
                totalDownloadBytes = 0
            }
        }
    }

    // MARK: - Export

    /// Fetches the data export and triggers the share sheet.
    public func requestExport() async {
        guard !isDangerousOperationInProgress else { return }
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            isDangerousOperationInProgress = true
            error = nil
        }
        defer {
            try? workPermit.commit(ticket) {
                isDangerousOperationInProgress = false
            }
        }
        do {
            let data = try await repository.exportData()
            try workPermit.commit(ticket) {
                exportData = data
                showShareSheet = true
            }
        } catch is CancellationError {
            return
        } catch let appErr as AppError {
            try? workPermit.commit(ticket) {
                error = appErr
            }
        } catch {
            try? workPermit.commit(ticket) {
                self.error = .offline
            }
        }
    }

    // MARK: - Sign out

    public func signOut() async {
        await onSignOut()
    }
}
