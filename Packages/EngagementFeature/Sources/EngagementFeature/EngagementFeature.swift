/// EngagementFeature — progress dashboard, streak, flow-points, tier, badges, reviews, journeys.
///
/// Public API surface for P5.1:
/// - ``EngagementRepository`` — shared data layer (dashboard/streak/progress/points/tier)
/// - ``DashboardView`` — SwiftUI progress dashboard with Swift Charts
/// - ``DashboardModel`` — `@Observable` view model for the dashboard
/// - ``DashboardSnapshot`` — immutable aggregate of the three engagement endpoints
///
/// Public API added in P5.12:
/// - ``CelebrationEvent`` — typed reward moments features enqueue
/// - ``CelebrationPresenter`` — single source of truth; serialises a queue into one sequence
/// - ``CelebrationView`` — full-screen overlay; mount once at a feature root
///
/// Public API added in P5.2:
/// - ``StreakView`` — 30-day heatmap, shields, milestone ladder, at-risk banner
/// - ``StreakModel`` — `@Observable` view model; fires one-per-day streak celebrations
/// - ``HeatmapDay`` — a single day entry for the heatmap grid
///
/// Public API added in P5.3 (reworked W2-SURFACES):
/// - ``BadgesView`` — the earned badges the server lists, with track filtering
/// - ``BadgesModel`` — `@Observable` view model; detects newly earned badges and routes them
///   through ``CelebrationPresenter``
/// - ``BadgeCatalog`` — names award ids from the backend's badge definitions (never the raw id)
/// - ``AchievementTrack`` — display enum for the badge tracks
///
/// Public API added in P5.4 (reworked W2-SURFACES):
/// - ``FlowPointsView`` — Insight Points: balance hero ("—" until stated), ledger, cosmetics shop
/// - ``FlowPointsModel`` — `@Observable` view model; `rewardsOffered` gates rewards (Q1)
/// - ``ShopItemAction`` — buy / cannot afford / needs tier / balance unknown (no equip or owned)
/// - ``ShopPurchaseOutcome`` — the one place the shop purchase's error codes are matched
/// - ``EngagementRepository.readFlowPoints(forceRefresh:)`` — balance + ledger + rewards, with freshness
/// - ``EngagementRepository.readShop(forceRefresh:)`` — the cosmetics catalogue, with freshness
/// - ``EngagementRepository.purchaseShopItem(itemId:)`` — `POST /book/me/shop {itemId}`
/// - ``EngagementRepository.redeemReward(rewardId:)`` — `POST /book/me/flow-points/redeem {rewardId}`
///
/// Public API added in P5.5 (reworked W2-SURFACES):
/// - ``TierView`` — current tier, the server's per-metric progress, the server's ladder
/// - ``TierModel`` — `@Observable` view model; a per-account `.tierUp` celebration guard
/// - ``EngagementRepository.readTier(forceRefresh:)`` — the tier body from `GET /book/me/tier`
/// - ``EngagementRead`` / ``EngagementFreshness`` — a cached value's server time and source (CL-111)
///
/// Public API added in P5.6:
/// - ``JourneysListView`` — list of all available curated multi-book paths with gradient covers
/// - ``JourneyDetailView`` — ordered book sequence, user progress, and Start/Continue action
/// - ``JourneysModel`` — `@Observable` view model for the journey catalog; owns one
///   ``JourneyDetailModel`` per journey
/// - ``JourneyDetailModel`` — `@Observable` view model for a single journey's progress
///   ("not started" is the server's absent `progress`, never an error)
/// - ``JourneysRepository`` — data layer for `GET /book/books/journeys`,
///   `GET /book/me/journeys/{id}`, `POST /book/me/journeys/{id}/start` (409
///   `already_started` re-reads; 400 `max_journeys` is a ``JourneyStartRefusal``)
///
/// Public API added in P5.9:
/// - ``ReviewsView`` — hub: due-count hero, start session CTA, pending/held grade badges
/// - ``ReviewSessionView`` — full-screen session: card front → back flip → Again/Hard/Good/Easy grades
/// - ``ReviewsModel`` — `@Observable` view model; owns load and session state machines
/// - ``ReviewsRepository`` — actor data layer: `GET /book/me/reviews`,
///   in-memory + SwiftData cache, and grades made durable **before** they are sent
///   in the shared account-scoped mutation journal (`PendingMutation`, kind
///   `reviewGrade`) via ``ReviewGradeJournal``. It does NOT send them:
///   `POST /book/me/reviews/{cardId}` is dispatched by `SyncEngine`, the one
///   drainer of that journal, reached through ``ReviewGradeDispatchTrigger``
/// - ``ReviewsDeck`` / ``ReviewGradeReceipt`` — server scheduling truth kept separable
///   from grades this device has not had acknowledged
/// - ``ReviewNotificationScheduler`` — actor; schedules one UNCalendarNotificationTrigger per due batch
/// - ``FSRSScheduler`` — pure FSRS-5 port (19 weights); deterministic scheduling for offline use
/// - ``FSRSGrade`` — `again / hard / good / easy` with `localizedTitle` and `intervalHint`
/// - ``FSRSScheduleInput`` / ``FSRSScheduleResult`` — input/output types for the scheduler
///
/// Public API added in P5.7:
/// - ``SeasonalEventView`` — active event card with live server-time countdown, join CTA,
///   daily + total progress bars, completion banner, and empty/error states
/// - ``SeasonalEventModel`` — `@Observable` view model; maintains a 1 Hz countdown loop
///   anchored to server time (via HTTP `Date` header offset) and routes completion through
///   ``CelebrationPresenter``
/// - ``SeasonalEventRepository`` — actor-based data layer for `GET /book/events/active`,
///   `POST /book/me/events/{id}/join`, `GET /book/me/events/{id}/progress` (404 = not
///   joined). There is no progress POST: event progress is server-derived (OD-07)
///
/// Public API added in P5.8:
/// - ``NotebookView`` — searchable, tag-filterable notebook; pushed from the
///   Library tab as `LibraryRoute.notebook`
/// - ``NotebookModel`` — `@Observable` view model; search/filter/edit/delete; offline-first
/// - ``NotebookRepository`` — actor; GET/PATCH/DELETE notebook entries; offline outbox via CachedKeyValue
///
/// The saved-books shelf that once shared this screen is gone: the account's
/// saved set has exactly one owner, `LibraryFeature`'s `SavedBooksStore`, and the
/// Library tab renders it as the saved lane. ``NotebookRepository``'s own
/// `/book/me/saved` read and `savedToggle` outbox kind are retained only for
/// durable-outbox decode compatibility; nothing renders them.
///
/// Public API added in P5.10:
/// - ``CommitmentsView`` — list of active/done if-then commitments with overdue reflection CTA
/// - ``CreateCommitmentView`` — modal sheet for composing a new if-then plan with 3/7-day follow-up
/// - ``CommitmentReflectionView`` — follow-up modal: outcome selection + free-text reflection
/// - ``CommitmentsModel`` — `@Observable` view model owning load/create/reflect lifecycle
/// - ``CommitmentRepository`` — actor; GET|POST /book/me/commitments, PATCH /{id} (a
///   detail is derived from the list: there is no item GET); schedules
///   UNCalendarNotificationTrigger for a server-confirmed commitment's follow-up. No
///   offline queue: an offline write fails and the form keeps the draft (CL-109)
///
/// Public API added in P5.11:
/// - ``ScenariosView`` — hub: my past submissions (status + points), community inspiration
/// - ``ComposeScenarioView`` — calm modal compose UX with per-field char limits and validation
/// - ``ScenarioDetailView`` — full-screen detail: all fields, moderation status banner, points
/// - ``ScenarioRow`` — list row for a user scenario with scope tag and status badge
/// - ``ScenarioStatusBadge`` — pill badge conveying pending/approved/rejected + points
/// - ``ScenariosModel`` — `@Observable` view model; owns fetch, validation, submit lifecycle
/// - ``ScenarioRepository`` — actor; GET|POST /book/me/books/{bookId}/chapters/{n}/scenarios.
///   A submit is sent once, never queued or auto-retried; `syncPendingUploads()` is an
///   inert drainer with no production producer (CL-109)
///
/// Public API added in P5.13:
/// - ``DailyGoalView`` — today's progress ring, seven-day habit week view, nudge message,
///   and goal-adjustment sheet
/// - ``DailyGoalModel`` — `@Observable` view model; loads real activity from
///   ``EngagementRepository``, reads/writes the goal via ``DailyGoalStore``
/// - ``DailyGoalStore`` — persists the user's daily goal (in minutes) to the App Group
///   `group.com.chapterflow` `UserDefaults` suite so widgets (P8.1) and reminders (P9.3)
///   can read it without depending on `EngagementFeature`
/// - ``DailyGoalState`` — immutable computed value type with `goalFraction`, `nudgeMessage`,
///   and `weekActivity`; exposed publicly for widget and reminder consumers
/// - ``DailyGoalDay`` — per-day habit indicator (date, minutesRead, fraction vs goal)
public enum EngagementFeature {
    public static let moduleName = "EngagementFeature"
}
