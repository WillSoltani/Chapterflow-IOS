import AuthKit
import EngagementFeature
import Foundation
import LibraryFeature
import Persistence
import SettingsFeature
import SyncEngine

/// Feature models whose state belongs to one authenticated session scope.
///
/// The composition root creates exactly one owner for each active scope. Views
/// borrow these models; they never construct account-owned state while rendering.
@MainActor
final class SessionFeatureModels {
    let scopeID: UUID
    let reviews: ReviewsModel
    let settings: SettingsModel
    /// The one notebook owner for this scope. The Library tab pushes the screen
    /// that reads it (`LibraryRoute.notebook`).
    let notebook: NotebookModel

    init(
        scopeID: UUID,
        graph: SessionPrivateGraph,
        onSignOut: @escaping () async -> Void,
        onAccountDeleted: @escaping () async -> Void
    ) {
        precondition(scopeID == graph.context.instanceID)
        self.scopeID = scopeID
        // WP-COVER-03: what the home-screen widget draws its cover FROM. The
        // producer joins the continue book against THIS session's cached
        // catalog and the process-wide cover cache the shelves fill — two
        // caches, no network — so it is built per session, from this session's
        // repository, and replaced when the next one begins.
        //
        // Attached BEFORE the seal is lifted, and in the same task, so the
        // first publish of this session already has somewhere to get a cover.
        // The order is what Swift guarantees between two `await`s in one task
        // and guarantees nothing about between two sibling tasks.
        //
        // A previous account's deletion SEALS the shared-state writer so a
        // publish already in flight cannot republish what the purge removed.
        // This session is a different account, and its widgets are its own.
        Task { [catalog = graph.widgetCoverCatalog] in
            await SharedStateWriter.shared.configure(
                coverProducer: WidgetCoverProducer.production(catalog: catalog)
            )
            await SharedStateWriter.shared.resumePublishing()
        }
        reviews = ReviewsModel(
            repository: graph.reviewsRepository,
            workPermit: graph.permit,
            analytics: graph.analytics
        )
        notebook = NotebookModel(repository: graph.notebookRepository)
        settings = SettingsModel(
            repository: graph.settingsRepository,
            preferences: graph.preferences,
            onSignOut: onSignOut,
            downloadInfoProvider: graph.downloadManager,
            accountContext: graph.context,
            workPermit: graph.permit,
            // Durable, retryable reading-settings writes (WP-WIRE-01, CF2-026):
            // preference changes land in the account-scoped outbox and drain via
            // the SyncEngine instead of a fire-and-forget PATCH that could be lost.
            readingSettingsJournal: PendingMutationReadingSettingsJournal(
                container: graph.persistence.controller.container,
                triggerSync: { [syncEngine = graph.syncEngine] userId in
                    await syncEngine.triggerDrain(userId: userId)
                }
            ),
            // Real consent seam (WP-WIRE-02): the toggle reaches the live
            // analytics facade instead of the default no-op applyConsent.
            privacyService: graph.privacyService,
            // WP-ACCOUNT-02: the local half of account deletion. Built from this
            // account's own resource bundle and download manager, so the purge
            // reaches this account's store, its download files and its
            // `UserDefaults` namespace — and can reach no other account's.
            accountErasure: LiveAccountErasure(
                resources: graph.persistence,
                downloads: graph.downloadManager,
                // WP-ACCOUNT-02 round 3: the stores the namespace does NOT
                // address — the App Group the widgets and the Share/Action
                // extensions share with the app. Without this the purge left a
                // deleted account's streak, next review and continue-reading
                // book in the group, and the home-screen widget could go on
                // rendering them.
                appGroup: .production()
            ),
            // Carries the confirmed outcome across the sign-out boundary to the
            // signed-out entry surface, which `AuthFlowModel` reads once.
            lifecycleNoticeStore: UserDefaultsAccountLifecycleNoticeStore(),
            // WP-ACCOUNT-02: what stops this account's writers between the
            // server's confirmation and the purge. Without it a drain already in
            // flight posts for a deleted account and writes its ledger rows back
            // into the store the purge just swept.
            accountWorkQuiesce: SessionAccountWorkQuiesce(
                syncEngine: graph.syncEngine,
                downloads: graph.downloadManager
            ),
            // WP-ACCOUNT-02: the durable record of a purge a confirmed deletion
            // owes. Device-level, like the notice store, because an
            // account-prefixed key would be erased by the very purge whose
            // completion it tracks. `AppModel` reads it at launch and finishes
            // any purge that was interrupted.
            purgeDebtStore: UserDefaultsAccountPurgeDebtStore(),
            // WP-ACCOUNT-02: ending the session for an account that no longer
            // exists. Distinct from `onSignOut` because a failed LOCAL sign-out
            // must not hand a deleted account's session back — the permit stays
            // closed and the signed-out entry surface, which reads the deletion
            // notice, is reached either way.
            onAccountDeleted: onAccountDeleted
        )
    }

    init(
        scopeID: UUID,
        notebook: NotebookModel,
        reviews: ReviewsModel,
        settings: SettingsModel
    ) {
        self.scopeID = scopeID
        self.notebook = notebook
        self.reviews = reviews
        self.settings = settings
    }
}

// MARK: - Account work quiesce

/// Stops the background work one account owns, and waits for it.
///
/// Used by account deletion between the server's confirmation and the local
/// purge. Both calls JOIN rather than merely cancel:
///
/// - `SyncEngine.stop()` cancels the drain and network monitor and awaits them,
///   and leaves `acceptsDrainTriggers` false, so no later trigger — including
///   the reading-settings journal's — can start another pass for this account.
/// - `DownloadManager.cancelAll()` cancels and awaits every transfer in flight
///   while KEEPING the manager active, which the erasure needs: `pause()` would
///   move it to `.paused`, and `deleteAllBookDownloads` throws `.inactive`
///   there, turning a quiesce into a failed download purge.
///
/// The full scope teardown (`SessionScope.quiesce`/`invalidate`) still runs on
/// the sign-out that follows; this is the earlier, narrower stop the ordering
/// needs.
@MainActor
struct SessionAccountWorkQuiesce: AccountWorkQuiescing {
    private let syncEngine: SyncEngine
    private let downloads: DownloadManager

    init(syncEngine: SyncEngine, downloads: DownloadManager) {
        self.syncEngine = syncEngine
        self.downloads = downloads
    }

    func quiesceAccountWork() async {
        await syncEngine.stop()
        await downloads.cancelAll()
    }
}
