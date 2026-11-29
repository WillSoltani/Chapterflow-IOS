import AuthKit
import CoreKit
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

    /// The one streak owner for this scope.
    ///
    /// It is both a screen's model (Profile → Streak) and the thing
    /// `StreakActivityHook` observes, so it has to be owned per scope rather
    /// than made per view: a second instance would be a second countdown.
    let streak: StreakModel

    /// The one daily-goal owner for this scope. Reads and writes THIS account's
    /// goal store, so changing the goal cannot move another account's ring.
    let dailyGoal: DailyGoalModel

    /// The production producer of the App Group snapshot.
    ///
    /// `DashboardModel` is deliberately not mounted as a screen — its content
    /// duplicates Home's Today sections and the Profile stats, and the design
    /// spec forbids a dashboard for its own sake. What it is here for is
    /// `fetchDashboardSnapshot`, which is what WRITES the snapshot the widgets
    /// and the Live Activity read. Before this package that call had no
    /// production caller at all, so everything downstream of it was
    /// honest-and-empty.
    let dashboard: DashboardModel

    /// The one celebration presenter for this scope (CL-045, OD-07). The streak
    /// model enqueues into it and the authenticated shell draws it — once, in
    /// `mainTabView`. `MilestonePolicy` drops everything that is not a real
    /// milestone. Owned per scope, so a milestone measured for one account is
    /// never drawn over the next one's shell.
    let celebrations: CelebrationPresenter

    /// Badges, Tier, Insight Points & Shop, Journeys, the Seasonal Event,
    /// Commitments and the chapter-end Apply sheet: their repositories and
    /// models, once per scope, from this scope's graph (CL-044, invariant 19).
    /// `nil` only for an owner a test assembled without a graph, which then
    /// offers Streak and Today's Goal alone.
    let engagementSurfaces: SessionEngagementSurfaces?

    /// Where the background snapshot publish gets its time from iOS.
    private let backgroundTasks: any BackgroundTaskAsserting

    /// The background publish in flight, retained so the next background
    /// transition or this scope's end can cancel it (AGENTS §9: a durable write
    /// is never a fire-and-forget task).
    private let backgroundPublish = TaskSlot()
    /// Closes that publish's window and ends its assertion; `nil` when none.
    private var endBackgroundPublishHold: (() -> Void)?

    init(
        scopeID: UUID,
        graph: SessionPrivateGraph,
        onSignOut: @escaping () async -> Void,
        onAccountDeleted: @escaping () async -> Void,
        accountStepUp: AccountStepUp? = nil,
        onAccountDeactivated: (() async -> Void)? = nil
    ) {
        precondition(scopeID == graph.context.instanceID)
        self.scopeID = scopeID
        let celebrations = CelebrationPresenter()
        self.celebrations = celebrations
        engagementSurfaces = SessionEngagementSurfaces(graph: graph, celebrations: celebrations)
        backgroundTasks = SystemBackgroundTasks.shared
        streak = StreakModel(
            repository: graph.engagementRepository,
            // This scope's presenter, which the authenticated shell draws.
            celebrationPresenter: celebrations,
            workPermit: graph.permit,
            // Once a day PER ACCOUNT: the guard lives in this account's own
            // namespace, never the process-global key (invariant 12).
            celebrationDayStore: graph.keyValueStore
        )
        dailyGoal = DailyGoalModel(
            repository: graph.engagementRepository,
            // This account's store, the same one the repository publishes from.
            store: graph.dailyGoalStore,
            // The same writer the erase seal covers, so a goal changed during a
            // deletion is dropped with everything else rather than republished.
            sharedState: SharedStateWriter.shared,
            // Bound to this scope: after it ends, loads commit nothing and a
            // goal change publishes nothing (W0-ENGAGE02, invariant 16).
            workPermit: graph.permit
        )
        dashboard = DashboardModel(repository: graph.engagementRepository)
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
                appGroup: .production(),
                // CL-176: the process's book-cover cache, which Persistence
                // cannot reach. Reported erased only after this returns.
                eraseBookArtworkCache: { await BookArtworkCache.eraseAll() }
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
            onAccountDeleted: onAccountDeleted,
            // STEPUP (OD-13): a `reauth_required` delete confirms this account
            // in the delete sheet and replays once.
            accountStepUp: accountStepUp,
            // DEACTIVATE (CL-028): after the server confirms, a teardown that
            // sends nothing more for this account and never resumes it.
            onAccountDeactivated: onAccountDeactivated
        )
        activateEngagement()
    }

    init(
        scopeID: UUID,
        notebook: NotebookModel,
        reviews: ReviewsModel,
        settings: SettingsModel,
        streak: StreakModel,
        celebrations: CelebrationPresenter,
        dailyGoal: DailyGoalModel,
        dashboard: DashboardModel,
        engagementSurfaces: SessionEngagementSurfaces? = nil,
        backgroundTasks: any BackgroundTaskAsserting = SystemBackgroundTasks.shared
    ) {
        self.scopeID = scopeID
        self.notebook = notebook
        self.reviews = reviews
        self.settings = settings
        self.streak = streak
        self.celebrations = celebrations
        self.dailyGoal = dailyGoal
        self.dashboard = dashboard
        self.engagementSurfaces = engagementSurfaces
        self.backgroundTasks = backgroundTasks
    }

    // MARK: - Engagement drive

    /// Starts this account's engagement graph.
    ///
    /// Two things happen here, in this order and in one task. A previous
    /// account's deletion SEALS the shared-state writer so a publish already in
    /// flight cannot republish what the purge removed; this session is a
    /// different account and its widgets are its own, so the seal is lifted
    /// before anything this session owns could publish through it — including
    /// a goal change, which `DailyGoalModel` writes straight to the App Group.
    ///
    /// Then the streak loads. It is the only thing driven at activation: it is
    /// what `StreakActivityHook` observes, so without it the lock-screen
    /// countdown has no truth to state until somebody opens the streak screen.
    /// The App Group snapshot is NOT published here — see
    /// ``publishSnapshotForBackground()``.
    private func activateEngagement() {
        Task { [streak] in
            await SharedStateWriter.shared.resumePublishing()
            streak.refreshForForeground()
        }
    }

    /// Re-drives the streak on a foreground return.
    ///
    /// Rationed by the repository's TTL — it does not force a refresh, so a
    /// return inside the window costs no request and nothing polls. What DOES
    /// change on every return is the wall clock, which is what decides whether
    /// the streak is at risk and when its countdown ends, so the lock screen is
    /// reconciled even when the server's answer is unchanged.
    func refreshEngagementForForeground() {
        streak.refreshForForeground()
    }

    /// Publishes the App Group snapshot as the app leaves the foreground.
    ///
    /// This is the production producer of the snapshot all four home-screen
    /// widgets read, and the moment it runs is a deliberate choice — see
    /// `DashboardModel.publishSnapshot(within:)`: the publish ends in a widget-timeline
    /// reload, which is both measurably expensive on the path the reader waits
    /// on and pointless while they are still looking at the app rather than at
    /// the widget.
    ///
    /// The publish runs inside exactly ONE background-task assertion, begun
    /// before its first request and ended once — when the write has committed,
    /// or when iOS expires the time. Expiry closes the publish's window, so a
    /// write that has not started by then never does (invariant 9).
    ///
    /// A newer background transition replaces a publish still in flight, so
    /// at most one assertion is ever held.
    func publishSnapshotForBackground() {
        cancelBackgroundPublish()
        let window = SessionWorkPermit()
        let hold = BackgroundAssertionHold(tasks: backgroundTasks)
        hold.begin(named: "engagement.snapshot") { window.invalidate() }
        endBackgroundPublishHold = {
            window.invalidate()
            hold.end()
        }
        backgroundPublish.start { [dashboard] in
            await dashboard.publishSnapshot(within: window)
            hold.end()
        }
    }

    /// Stops the background publish in flight: its window closes first, so
    /// nothing more can be written, then its requests are cancelled and its
    /// assertion ends — once.
    private func cancelBackgroundPublish() {
        endBackgroundPublishHold?()
        endBackgroundPublishHold = nil
        backgroundPublish.cancel()
    }

    /// Ends what this scope put on surfaces outside its own screens, before
    /// another scope can exist: a background publish still in flight, the
    /// streak countdown on the lock screen (invariant 10) and any celebration
    /// still queued (invariant 12). Called by `SessionCoordinator` whenever it
    /// drops this owner.
    ///
    /// The models that reach those surfaces are ended FIRST. On the
    /// authoritative signed-out and account-replacement paths the scope's
    /// permit stays valid for several awaits after this returns, so without
    /// these fences a streak answer in flight would commit in that gap and
    /// re-present this account's countdown — or queue its milestone — after
    /// the withdrawal below, and a goal write still queued would land in the
    /// App Group after the scope ended. (The background publish is fenced by
    /// its own window, closed by `cancelBackgroundPublish()`.)
    func endScope() {
        cancelBackgroundPublish()
        streak.endScope()
        dailyGoal.endScope()
        streak.activityHook.withdrawForScopeEnd()
        celebrations.dismissAll()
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

// MARK: - Notebook composition

extension NotebookOutboxDispatcher {
    /// The notebook's hand-off to this scope's `SyncEngine`, bound to one
    /// account: the engine is the only dispatcher of the rows the notebook
    /// journals (CL-075), and the banner count is the engine's notebook-family
    /// count for that account.
    static func syncEngine(_ engine: SyncEngine, accountID: String) -> NotebookOutboxDispatcher {
        NotebookOutboxDispatcher(
            drain: { await engine.drainPendingWork(userId: accountID) },
            retry: { await engine.retryNotebookWrites(userId: accountID) },
            unsavedCount: { try await engine.notebookUnsavedWriteCount(userId: accountID) },
            retryableCount: { try await engine.notebookRetryableWriteCount(userId: accountID) }
        )
    }
}
