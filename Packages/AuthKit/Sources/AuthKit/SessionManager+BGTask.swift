#if os(iOS)
import Foundation
import BackgroundTasks
import CoreKit

// BGAppRefreshTask is an ObjC class designed for cross-thread use; the
// @unchecked Sendable conformance is safe here.
// concurrency-invariant: the system task exposes no client-mutable state
// beyond its own thread-safe callbacks (setTaskCompleted/expirationHandler),
// so passing it across isolation domains introduces no data race.
extension BGAppRefreshTask: @unchecked Sendable {}

extension SessionManager {

    /// The `BGTaskScheduler` identifier for proactive token refresh.
    ///
    /// This value must be listed in the app target's `Info.plist` under the
    /// `BGTaskSchedulerPermittedIdentifiers` key before the scheduler will
    /// honour the registration.
    public nonisolated static let bgRefreshIdentifier = BackgroundTaskIdentity.tokenRefresh.identifier

    /// Attaches the token-refresh handler to the identifier
    /// ``BackgroundTaskLaunchRegistrar`` registered at launch.
    ///
    /// It never registers with the system scheduler (NL-app-store-submission-17):
    /// `ChapterFlowApp.init()` registers every identifier once, synchronously,
    /// and `BGTaskScheduler` raises on a duplicate. Repeated calls re-attach.
    public nonisolated func registerBackgroundRefresh(on registrar: BackgroundTaskLaunchRegistrar = .shared) {
        registrar.attach(.tokenRefresh) { [weak self] run in
            guard let self else {
                registrar.schedule(.tokenRefresh)
                run.complete(success: false)
                return
            }
            await self.handleBackgroundRefresh(run)
        }
    }

    /// Schedules a background app-refresh task to run no earlier than `earliest`.
    ///
    /// Call when the app enters the background (observe `ScenePhase.background`).
    /// The default `earliest` is 1 hour from now to stay ahead of Cognito's
    /// default 1-hour id_token expiry.
    public nonisolated func scheduleBackgroundRefresh(
        earliest: Date = Date(timeIntervalSinceNow: 3600)
    ) {
        let request = BGAppRefreshTaskRequest(identifier: Self.bgRefreshIdentifier)
        request.earliestBeginDate = earliest
        try? BGTaskScheduler.shared.submit(request)
    }

    // MARK: - Private

    private func handleBackgroundRefresh(_ run: BackgroundTaskRun) async {
        // Reschedule immediately so we don't miss the next window.
        scheduleBackgroundRefresh()

        let work = Task { try await self.refresh() }
        run.onExpiration { work.cancel() }
        do {
            try await work.value
            run.complete(success: true)
        } catch {
            run.complete(success: false)
        }
    }
}
#endif
