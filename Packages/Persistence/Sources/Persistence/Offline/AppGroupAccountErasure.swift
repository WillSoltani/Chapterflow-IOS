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
    /// (``SharedCaptureIdentityStore/fingerprintKey``), and the App-Intent
    /// artifacts below.
    ///
    /// The fingerprint is a one-way digest, but it is still this account's — it
    /// is what identifies its captures — and an account that is gone leaves no
    /// name on the device for a later capture to be stamped with.
    ///
    /// ### The outbox key is NARROWED, not removed
    ///
    /// ``ExtensionOutbox/outboxKey`` is the one key here that is not this
    /// account's alone. Every row in it carries a ``CaptureAttribution``, so the
    /// same value can hold captures stamped for a DIFFERENT account signed in on
    /// this device and captures no account could be named for — work a share
    /// sheet already told somebody was kept. Deleting the key took all of them.
    /// ``AppGroupAccountPurge`` rewrites the payload through
    /// ``ExtensionOutbox/purgeRows(attributedTo:)`` instead, keeping every row
    /// that is not this account's, and only the keys in
    /// ``removedWholesale`` are deleted outright.
    ///
    /// What that leaves behind, stated rather than hidden: an element the build
    /// cannot decode is carried across, because nothing can read whose capture
    /// it is, and destroying another account's work is the worse of the two
    /// errors. Its content is unreadable to this build either way.
    public static var extensionStaging: [String] {
        removedWholesale + [ExtensionOutbox.outboxKey]
    }

    /// The staging keys that are this account's outright, and are deleted as a
    /// whole. Everything in ``extensionStaging`` except the capture outbox.
    public static var removedWholesale: [String] {
        [SharedCaptureIdentityStore.fingerprintKey] + intentArtifacts
    }

    /// The App-Intent artifacts: accumulated reading minutes, the Control
    /// Center audio command and its optimistic playing state, and the pending
    /// control navigation.
    ///
    /// The shipping app has no writer for these — `AppModel` only PRESERVES
    /// them, because WP-ID-01A found them ownerless and WP-ID-01B has not yet
    /// given them an owner. They are erased here anyway: an account that is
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

    /// The tree ``FileStore/appGroup(subdirectory:)`` roots at: downloaded
    /// audio and chapter payloads in the shared container.
    public static let sharedDownloadsDirectory = "Downloads"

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

    public init(erased: [AccountLocalStore], failed: [AccountLocalStore]) {
        self.erased = erased
        self.failed = failed
    }

    /// True only when every App Group store was measured gone.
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

    public init(
        sharedState: SharedStateWriter,
        staging: UserDefaults?,
        containerRoot: URL?,
        widgets: any WidgetSurfaceRefreshing = LiveWidgetSurfaceRefresh()
    ) {
        self.sharedState = sharedState
        self.staging = staging
        self.containerRoot = containerRoot
        self.widgets = widgets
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
    public func purge(accountFingerprint: String) async -> AppGroupPurgeOutcome {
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
        // rewritten to drop this account's rows and keep everyone else's. Both
        // halves are ANDed: a narrowed rewrite that could not be confirmed is
        // not a cleared store, and neither is a key that would not go.
        let stagingKeysCleared = removeKeys(AppGroupAccountKeys.removedWholesale)
        let capturesCleared = purgeStagedCaptures(of: accountFingerprint)
        record(
            .appGroupExtensionStaging,
            cleared: stagingKeysCleared && capturesCleared
        )

        // The shared download tree, and only that. `ChapterFlow.store` is in
        // this container too and is deliberately left where it is: it holds the
        // guest catalog and search index rather than this account's rows, and
        // this process has it OPEN — the sign-out that runs next on the
        // deletion path deletes and saves through that same connection.
        // Removing a SQLite file together with its `-wal` and `-shm` under a
        // live connection corrupts the database, and the re-read below would
        // have reported the file gone without answering that. See
        // ``AccountErasureExclusion/appGroupSharedAppStore``.
        record(
            .appGroupSharedDownloads,
            cleared: removeContainerItems([AppGroupContainerPaths.sharedDownloadsDirectory])
        )

        // Last, and only here. WidgetKit re-renders from what it can read now;
        // asking for that before the removals would have re-rendered the
        // deleted account's data instead of the widget's empty state.
        widgets.reloadWidgetSurfaces()

        return AppGroupPurgeOutcome(erased: erased.sorted(), failed: failed.sorted())
    }

    /// Drops the staged captures stamped for this account and keeps the rest.
    ///
    /// Returns whether a re-read confirmed no row of this account's remains. A
    /// store this process cannot address answers `false` for the same reason
    /// ``removeKeys(_:)`` does: unanswerable is never cleared.
    private func purgeStagedCaptures(of fingerprint: String) -> Bool {
        guard let staging else { return false }
        let key = ExtensionOutbox.outboxKey
        guard let rewrite = StagedCapturePurge.removingRows(
            attributedTo: fingerprint,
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
            attributedTo: fingerprint,
            in: ExtensionOutbox.stagedCaptures(in: staging.data(forKey: key))
        )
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
