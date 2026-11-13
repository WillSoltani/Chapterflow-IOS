import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

// MARK: - Keys

/// Every App Group `UserDefaults` key this app puts account content under.
///
/// The App Group suite is not addressed by an account's
/// `account.<storageNamespace>.` prefix, so ``AccountDefaultsPurge`` — which
/// sweeps by that prefix — cannot reach any of these. They are the account's
/// content all the same: the streak, the due-review count, the daily goal and
/// the book, chapter and progress the home-screen widgets render, plus what the
/// Share and Action extensions staged for the app to import.
public enum AppGroupAccountKeys {
    /// What the widgets read. Written by ``SharedStateWriter`` on every
    /// dashboard refresh, and by ``SharedStateWriter/updateGoalState(goalMinutes:progressMinutes:)``
    /// when the goal changes.
    public static var widgetSnapshot: [String] { SharedStateKeys.all }

    /// What an external surface staged for the app: the Share/Action extension
    /// outbox (``ExtensionOutbox/outboxKey`` — the text, links and Ask queries
    /// the reader saved into ChapterFlow), the capture-attribution fingerprint
    /// the extensions read to name the signed-in account
    /// (``SharedCaptureIdentityStore/fingerprintKey``), the capture session
    /// windows (``CaptureSessionWindows/key``), and the App-Intent artifacts
    /// below.
    ///
    /// The fingerprint is a one-way digest, but it is still this account's — it
    /// is what identifies its captures — and an account that is gone leaves no
    /// name on the device for a later capture to be stamped with.
    ///
    /// ### The outbox and window keys are NARROWED, not removed
    ///
    /// ``CaptureSessionWindows/key`` holds every account's session windows on
    /// this device: the purge removes the erased fingerprint's windows, and
    /// only after its captures' removal was confirmed by a re-read, so a purge
    /// that failed keeps the windows its retry needs. Every other account's
    /// windows stay.
    ///
    /// ``ExtensionOutbox/outboxKey`` is not this account's alone either. Every row in it carries a ``CaptureAttribution``, so the
    /// same value can hold captures stamped for a DIFFERENT account signed in on
    /// this device and captures no account could be named for — work a share
    /// sheet already told somebody was kept. Deleting the key took all of them.
    /// ``AppGroupAccountPurge`` rewrites the payload through the rule
    /// ``ExtensionOutbox/purgeRows(attributedTo:sessionWindows:at:)`` shares
    /// instead, keeping every row that is not this account's, and only the
    /// keys in ``removedWholesale`` are deleted outright.
    ///
    /// The policy is the owner's (CAPTURE-RESIDUE, CL-029; OWNER_DECISIONS §O
    /// O10 addendum, 2026-11-05: "yes, purge them"). The erasure removes the
    /// rows stamped for this account AND the unattributed rows whose
    /// `createdAt` lies inside one of this account's capture session windows
    /// (``CaptureSessionWindow``; a window still open ends at the purge) and
    /// inside no other account's window. A
    /// window opens when a session scope publishes the account's fingerprint
    /// and closes only on an authoritative end of that session, so a capture
    /// staged unattributed while a scope failure had cleared the key under a
    /// still-valid session is still this account's. Windows are not widened
    /// for clock skew: over-purging another account's work is the worse error.
    ///
    /// What that leaves behind, stated rather than hidden. Three kinds of
    /// element survive the rewrite:
    /// - a row stamped for a DIFFERENT account, which is that account's work;
    /// - a row staged as unattributed OUTSIDE every one of this account's
    ///   windows (inside another account's, or while no account's session was
    ///   open), or inside one of this account's windows AND another account's
    ///   (windows overlap at a shared instant or when the clock moved back),
    ///   which decodes, keeps its text and is offered to the next account
    ///   that opens;
    /// - an element this build cannot decode, because nothing can read whose
    ///   capture it is.
    ///
    /// The last two are the residue an erasure cannot rule out: they are
    /// counted after the rewrite (``AppGroupPurgeOutcome/unattributedCaptureResidue``)
    /// and a receipt that carries any of them is not complete
    /// (``AccountErasureReceipt/isComplete``).
    public static var extensionStaging: [String] {
        removedWholesale + [ExtensionOutbox.outboxKey, CaptureSessionWindows.key]
    }

    /// The staging keys that are this account's outright, and are deleted as a
    /// whole. Everything in ``extensionStaging`` except the capture outbox and
    /// the capture session windows.
    public static var removedWholesale: [String] {
        [SharedCaptureIdentityStore.fingerprintKey] + intentArtifacts
    }

    /// The App-Intent artifacts: accumulated reading minutes, the Control
    /// Center audio command and its optimistic playing state, and the pending
    /// control navigation.
    ///
    /// The shipping app has no writer for these — `AppModel` only PRESERVES
    /// them, because WP-ID-01A found them ownerless and WP-ID-01B stamped only
    /// the widget snapshot, not these keys. They are erased here anyway: an account that is
    /// gone must not leave its reading minutes on the device for a later
    /// migration to credit to whoever signs in next.
    ///
    /// Spelled out rather than imported: `IntentKeys` lives in AppFeature,
    /// which sits above this package. AppFeature's
    /// `AccountDeletionCompositionTests` sees both and pins them together, so
    /// the two cannot drift apart silently.
    public static let intentArtifacts: [String] = [
        "appIntent.pendingReadingMinutes",
        "audioControlCommand",
        "controlIntent.pendingAction",
        "controlIntent.isAudioPlaying",
    ]
}

/// The files this app puts in the App Group container.
///
/// One name per `containerURL(forSecurityApplicationGroupIdentifier:)` call
/// site in the app — ``PersistenceController`` opened with `StorageMode.appGroup`
/// (the app-level shared store), ``FileStore/appGroup(subdirectory:)`` (the
/// shared download tree) and ``WidgetArtworkStore`` — plus the legacy widget
/// store an earlier build declared, which no call site opens any more.
/// `AppGroupSurfaceGuardTests` fails if a new call site lands without an entry
/// here.
///
/// Naming a path is not a promise to remove it. Two of the three are removed
/// by ``AppGroupAccountPurge``; the app-level store is named so the enumeration
/// can say what it is and why an account's deletion leaves it standing — see
/// ``AccountErasureExclusion/appGroupSharedAppStore``.
public enum AppGroupContainerPaths {
    /// The legacy App Group SwiftData snapshot store (CL-101). An earlier build
    /// declared it for a continue-reading row; no production code ever opened
    /// it, and the type is gone. An install that did create one may still hold
    /// a book, chapter and progress in it, so the purge removes the file — and
    /// its `-wal` and `-shm` — by this literal name.
    public static let widgetSnapshotStore = "AppGroupSnapshot.store"

    /// The store a `PersistenceController(storage: .appGroup)` opens — the
    /// app's own, not an account's, and NOT removed by the purge.
    ///
    /// `DefaultAppPersistenceLoader` opens it at bootstrap and the process
    /// holds that single connection for its whole life: the signed-out browse
    /// caches the catalog and the search index through it, and the sign-out
    /// that follows a confirmed deletion deletes and saves through it. Account
    /// rows are somewhere else entirely, under
    /// `accounts/<storageNamespace>/ChapterFlow.private.store`.
    ///
    /// Named here because the guard reads this list against the call sites, and
    /// because an erasure has to be able to say what it leaves and why. The
    /// reason is in ``AccountErasureExclusion/appGroupSharedAppStore``.
    public static let sharedMainStore = "ChapterFlow.store"

    /// ``WidgetArtworkStore/directoryName`` — the staged cover asset the
    /// widget draws over the generated placeholder. Pictures of what this
    /// account was reading, so it goes with the account.
    public static let widgetArtworkDirectory = WidgetArtworkStore.directoryName

    /// The tree ``FileStore/appGroup(storageNamespace:subdirectory:)`` roots
    /// at: downloaded audio and chapter payloads in the shared container, one
    /// subtree per account namespace.
    public static let sharedDownloadsDirectory = "Downloads"

    /// One account's own part of the shared download tree,
    /// `Downloads/<storageNamespace>` (SHARED-DL, CL-162). An erasure removes
    /// this and nothing else under ``sharedDownloadsDirectory``.
    public static func sharedDownloadsSubtree(storageNamespace: String) -> String {
        "\(sharedDownloadsDirectory)/\(storageNamespace)"
    }

    /// A SQLite store plus the two sidecars it writes beside itself. Removing
    /// the store alone would leave the account's rows readable from the
    /// write-ahead log.
    public static func storeFiles(_ name: String) -> [String] {
        [name, "\(name)-wal", "\(name)-shm"]
    }
}

// MARK: - Widget surfaces

/// Asks the system to re-render the surfaces that read this app's App Group
/// content.
///
/// A seam rather than a direct call so a purge can be proved to invalidate the
/// widgets AFTER it removed what they read, not before.
@MainActor
public protocol WidgetSurfaceRefreshing: Sendable {
    func reloadWidgetSurfaces()
}

/// The production refresh: WidgetKit timelines and, on iOS 18, Control Center
/// controls.
@MainActor
public struct LiveWidgetSurfaceRefresh: WidgetSurfaceRefreshing {
    public init() {}

    public func reloadWidgetSurfaces() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #if os(iOS)
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadAllControls()
        }
        #endif
        #endif
    }
}

/// Refreshes nothing: the default for call sites with no widget surface of
/// their own (previews, and tests whose subject is not the reload).
@MainActor
public struct NoopWidgetSurfaceRefresh: WidgetSurfaceRefreshing {
    public init() {}

    public func reloadWidgetSurfaces() {}
}

// MARK: - Outcome

/// What an App Group purge removed, and what it could not.
public struct AppGroupPurgeOutcome: Sendable, Equatable {
    public let erased: [AccountLocalStore]
    public let failed: [AccountLocalStore]
    /// How many staged captures the purge left that might have been the erased
    /// account's: rows staged as unattributed plus elements this build cannot
    /// decode, counted by a re-read after the rewrite. `nil` when the staging
    /// could not be read at all, which is unknown and never zero (CL-029).
    public let unattributedCaptureResidue: Int?

    public init(erased: [AccountLocalStore], failed: [AccountLocalStore], unattributedCaptureResidue: Int?) {
        self.erased = erased
        self.failed = failed
        self.unattributedCaptureResidue = unattributedCaptureResidue
    }

    /// True only when every App Group store was measured gone. This is the
    /// stores' answer, and what settles a purge debt; the residue is disclosed
    /// beside it (``AccountErasureReceipt/isComplete``), never folded in, so a
    /// residue the policy keeps cannot keep a debt owed forever.
    public var isComplete: Bool { failed.isEmpty }
}

// MARK: - AppGroupAccountPurge

/// The App Group half of an account erasure.
///
/// The account's private stores live under its own `storageNamespace`; these do
/// not. The App Group is shared with the widgets and the Share/Action
/// extensions, and the signed-in account's content is published into it
/// unnamespaced — which is why it survived a purge that swept only the
/// namespace, and why the home-screen widget could go on rendering a deleted
/// account's book, streak and progress ring.
///
/// Shared does not mean the account's, though: the same container holds the
/// app's own store, `ChapterFlow.store`, which this purge leaves standing. See
/// ``AppGroupContainerPaths/sharedMainStore``.
///
/// Every removal is followed by a re-read: a key or a file this could not
/// remove is reported as an unerased store rather than counted as removed. An
/// App Group this process cannot address at all — no suite, or no container URL
/// — is reported UNERASED for the same reason ``LiveAccountErasure`` reports an
/// unanswerable download store: an unanswerable store is never a cleared one,
/// and the purge debt that names it stays owed.
@MainActor
public struct AppGroupAccountPurge {
    private let sharedState: SharedStateWriter
    private let staging: UserDefaults?
    private let containerRoot: URL?
    private let widgets: any WidgetSurfaceRefreshing
    private let now: @Sendable () -> Date

    /// - Parameter now: the purge's clock: where a capture session window
    ///   still open ends. A test fixes it.
    public init(
        sharedState: SharedStateWriter,
        staging: UserDefaults?,
        containerRoot: URL?,
        widgets: any WidgetSurfaceRefreshing = LiveWidgetSurfaceRefresh(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sharedState = sharedState
        self.staging = staging
        self.containerRoot = containerRoot
        self.widgets = widgets
        self.now = now
    }

    /// The production purge: the one publisher the app actually writes through,
    /// the real App Group suite, and the real container.
    public static func production() -> AppGroupAccountPurge {
        AppGroupAccountPurge(
            sharedState: .shared,
            staging: productionStagingSuite(),
            containerRoot: productionContainerRoot()
        )
    }

    /// The real App Group `UserDefaults` suite — the one the extensions write
    /// and the widgets read.
    public static func productionStagingSuite() -> UserDefaults? {
        UserDefaults(suiteName: AppGroup.identifier)
    }

    /// The real App Group container directory, or `nil` when this process
    /// cannot address it.
    public static func productionContainerRoot() -> URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppGroup.identifier
        )
    }

    /// Removes every App Group store this account owns and reports, store by
    /// store, which of them a re-read found gone.
    ///
    /// - Parameter accountFingerprint: the erased account's
    ///   ``AccountFingerprint`` — the same one-way digest the extensions stamp
    ///   their rows with. It is what lets the capture outbox be narrowed to
    ///   this account instead of emptied; there is no default, because a caller
    ///   that got one for free would be silently destroying whatever the other
    ///   accounts on the device had staged.
    /// - Parameter storageNamespace: the erased account's namespace, which
    ///   addresses its own subtree of the shared download tree (SHARED-DL,
    ///   CL-162). Both production callers pass it. `nil` names no account, so
    ///   nothing under the tree is removed, and the store is reported cleared
    ///   only when the tree holds nothing at all: no account's files are taken
    ///   on a guess, and none is claimed gone without a look.
    public func purge(accountFingerprint: String, storageNamespace: String? = nil) async -> AppGroupPurgeOutcome {
        var erased: [AccountLocalStore] = []
        var failed: [AccountLocalStore] = []
        func record(_ store: AccountLocalStore, cleared: Bool) {
            if cleared { erased.append(store) } else { failed.append(store) }
        }

        // The widget snapshot, and the publisher that could put it back.
        // `eraseSharedState` cancels a debounced flush and seals further
        // publishes, so a dashboard fetch that completed moments before the
        // deletion cannot republish the deleted account's book afterwards.
        let valuesCleared = await sharedState.eraseSharedState()
        let snapshotStoreCleared = removeContainerItems(
            AppGroupContainerPaths.storeFiles(AppGroupContainerPaths.widgetSnapshotStore)
        )
        // And the cover art. The keys name the book; this is the PICTURE of it,
        // and leaving it is leaving imagery of a deleted account's reading in a
        // container the next account's widgets read from. It is ANDed into the
        // same store because a snapshot cleared of everything but its artwork
        // is not a cleared snapshot.
        let artworkCleared = removeContainerItems(
            [AppGroupContainerPaths.widgetArtworkDirectory]
        )
        record(
            .appGroupWidgetSnapshot,
            cleared: valuesCleared && snapshotStoreCleared && artworkCleared
        )

        // The account's own staging keys go outright; the capture outbox is
        // rewritten to drop the rows this account claims (stamped for it, or
        // unattributed inside its session windows) and keep everyone else's;
        // then, and only once that rewrite was confirmed, its windows go. All
        // three are ANDed: a narrowed rewrite that could not be confirmed is
        // not a cleared store, nor is a key or a window that would not go.
        let stagingKeysCleared = removeKeys(AppGroupAccountKeys.removedWholesale)
        let capturesCleared = purgeStagedCaptures(of: accountFingerprint)
        let windowsCleared = capturesCleared && removeSessionWindows(of: accountFingerprint)
        record(
            .appGroupExtensionStaging,
            cleared: stagingKeysCleared && capturesCleared && windowsCleared
        )

        // This account's subtree of the shared download tree, and only that:
        // another account's subtree is its own (SHARED-DL). `ChapterFlow.store` is in
        // this container too and is deliberately left where it is: it holds the
        // guest catalog and search index rather than this account's rows, and
        // this process has it OPEN — the sign-out that runs next on the
        // deletion path deletes and saves through that same connection.
        // Removing a SQLite file together with its `-wal` and `-shm` under a
        // live connection corrupts the database, and the re-read below would
        // have reported the file gone without answering that. See
        // ``AccountErasureExclusion/appGroupSharedAppStore``.
        record(.appGroupSharedDownloads, cleared: purgeSharedDownloads(storageNamespace: storageNamespace))

        // Counted after the rewrite, by a re-read: what the staging still holds
        // that might have been this account's (CL-029).
        let residue = unattributedCaptureResidue()

        // Last, and only here. WidgetKit re-renders from what it can read now;
        // asking for that before the removals would have re-rendered the
        // deleted account's data instead of the widget's empty state.
        widgets.reloadWidgetSurfaces()

        return AppGroupPurgeOutcome(
            erased: erased.sorted(),
            failed: failed.sorted(),
            unattributedCaptureResidue: residue
        )
    }

    /// The staged captures that might have been any account's: rows staged as
    /// unattributed, plus elements this build cannot decode. Rows stamped for an
    /// account are that account's and are not counted. `nil` when the staging
    /// cannot be addressed or its payload cannot be walked: an unread count is
    /// unknown, never zero.
    public func unattributedCaptureResidue() -> Int? {
        guard let staging else { return nil }
        let staged = ExtensionOutbox.stagedCaptures(in: staging.data(forKey: ExtensionOutbox.outboxKey))
        guard !staged.payloadIsUnreadable, !staged.storageIsUnavailable else { return nil }
        let unattributed = staged.rows.filter { row in
            if case .unattributed = row.attribution { return true }
            return false
        }
        return unattributed.count + staged.unreadableRowCount
    }

    /// Removes the erased account's own subtree of the shared download tree and
    /// re-reads. With no namespace, nothing is removed and the store counts as
    /// cleared only when the tree holds nothing anybody could own.
    private func purgeSharedDownloads(storageNamespace: String?) -> Bool {
        guard let storageNamespace else { return sharedDownloadsTreeIsEmpty() }
        guard DefaultAccountPersistenceLoader.isValid(storageNamespace: storageNamespace) else { return false }
        return removeContainerItems([
            AppGroupContainerPaths.sharedDownloadsSubtree(storageNamespace: storageNamespace),
        ])
    }

    private func sharedDownloadsTreeIsEmpty() -> Bool {
        guard let containerRoot else { return false }
        let tree = containerRoot.appending(path: AppGroupContainerPaths.sharedDownloadsDirectory)
        let manager = FileManager.default
        guard manager.fileExists(atPath: tree.path(percentEncoded: false)) else { return true }
        guard let items = try? manager.contentsOfDirectory(atPath: tree.path(percentEncoded: false)) else {
            return false
        }
        return items.isEmpty
    }

    /// Drops the staged captures this account claims — stamped for it, or
    /// unattributed inside one of its capture session windows, read through
    /// this purge's own `staging` suite — and keeps the rest.
    ///
    /// Returns whether a re-read confirmed no row of this account's remains. A
    /// store this process cannot address answers `false` for the same reason
    /// ``removeKeys(_:)`` does: unanswerable is never cleared. So does a window
    /// record that cannot be read: which unattributed rows are this account's
    /// is then unknown, and a purge that guessed would be claiming a removal it
    /// cannot scope.
    private func purgeStagedCaptures(of fingerprint: String) -> Bool {
        guard let staging, let windows = CaptureSessionWindows.read(in: staging) else { return false }
        let key = ExtensionOutbox.outboxKey
        let account = StagedCapturePurge.ErasedAccount(
            fingerprint: fingerprint, windows: windows, purgeTime: now()
        )
        guard let rewrite = StagedCapturePurge.removingRows(
            claimedBy: account,
            from: staging.data(forKey: key)
        ) else {
            // Bytes this build cannot walk. Rewriting them would destroy every
            // capture in them, including other accounts'. Refused, and reported
            // as an unerased store so the purge debt that named it stays owed.
            return false
        }
        guard rewrite.removedAny else { return true }
        if let payload = rewrite.payload {
            staging.set(payload, forKey: key)
        } else {
            staging.removeObject(forKey: key)
        }
        // Confirmed by re-reading the suite, exactly as ``removeKeys(_:)``
        // confirms its own removals — not by `synchronize()`, which no longer
        // carries a flush contract and reports failure on hosts where the write
        // plainly landed.
        return StagedCapturePurge.confirm(
            rewrite,
            claimedBy: account,
            in: ExtensionOutbox.stagedCaptures(in: staging.data(forKey: key))
        )
    }

    /// Removes the erased fingerprint's capture session windows, keeping every
    /// other account's, and returns whether a re-read confirmed it. Called only
    /// after the captures' purge was confirmed, so a purge that failed leaves
    /// the windows a retry (the launch purge-debt path) still needs.
    private func removeSessionWindows(of fingerprint: String) -> Bool {
        guard let staging else { return false }
        return CaptureSessionWindows.remove(of: fingerprint, in: staging)
    }

    /// Removes keys from the App Group suite and returns whether a RE-READ
    /// found them gone. No suite means this process cannot see the App Group at
    /// all, which is not the same as its being empty.
    private func removeKeys(_ keys: [String]) -> Bool {
        guard let staging else { return false }
        for key in keys {
            staging.removeObject(forKey: key)
        }
        return keys.allSatisfy { staging.object(forKey: $0) == nil }
    }

    /// Removes named items from the App Group container and returns whether a
    /// RE-READ found every one of them gone. An item that was never there is
    /// gone; a container this process cannot resolve is not answerable.
    private func removeContainerItems(_ names: [String]) -> Bool {
        guard let containerRoot else { return false }
        let manager = FileManager.default
        var cleared = true
        for name in names {
            let url = containerRoot.appending(path: name)
            let path = url.path(percentEncoded: false)
            if manager.fileExists(atPath: path) {
                try? manager.removeItem(at: url)
            }
            if manager.fileExists(atPath: path) {
                cleared = false
            }
        }
        return cleared
    }
}
