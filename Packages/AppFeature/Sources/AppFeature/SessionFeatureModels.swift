import EngagementFeature
import Foundation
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

    init(
        scopeID: UUID,
        graph: SessionPrivateGraph,
        onSignOut: @escaping () async -> Void
    ) {
        precondition(scopeID == graph.context.instanceID)
        self.scopeID = scopeID
        reviews = ReviewsModel(
            repository: graph.reviewsRepository,
            workPermit: graph.permit,
            analytics: graph.analytics
        )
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
            privacyService: graph.privacyService
        )
    }

    init(
        scopeID: UUID,
        reviews: ReviewsModel,
        settings: SettingsModel
    ) {
        self.scopeID = scopeID
        self.reviews = reviews
        self.settings = settings
    }
}
