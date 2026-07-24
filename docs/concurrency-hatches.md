# Concurrency escape-hatch inventory

Tracks every `nonisolated(unsafe)` and `@unchecked Sendable` in **product
`Sources`** (test targets under `Tests/` are out of scope). Produced by
**WP-CONC-AUDIT-01**.

- **Baseline (product Sources, non-comment):** `39`
  (`6` × `nonisolated(unsafe)` + `33` × `@unchecked Sendable`).
  Enforced by `scripts/concurrency-ratchet.sh` against
  `scripts/concurrency-hatches-baseline.txt`; the lane fails on any increase.
- **Pre-audit count:** `52` (`19` × `nonisolated(unsafe)` + `33` ×
  `@unchecked Sendable`). This audit **removed 13** `nonisolated(unsafe)`
  task-storage hatches by routing them through one shared holder.
- Per AGENTS.md §9, every **KEEP** hatch carries a `// concurrency-invariant:`
  comment stating its synchronization invariant. Hatches in this audit's four
  write roots (`CoreKit`, `EngagementFeature`, `PaywallFeature`, `AuthKit`)
  had that annotation added or confirmed by this WP. Hatches in other packages
  are inventoried here with their disposition; refreshing their invariant
  comments is deferred to the package owner (out of this WP's write
  scope) — most already carry an equivalent rationale comment.

## Counting method

The ratchet counts lines under `Packages/*/Sources` that match
`nonisolated(unsafe)` or `@unchecked Sendable`, **excluding comment-only lines**
(so documentation and the mandatory `// concurrency-invariant:` annotations are
never miscounted). A trailing comment on a real declaration line still counts.

## Discrepancy with the plan's stated counts

The v05 package outcome cited `~34 nonisolated(unsafe)` / `~62 @unchecked
Sendable` and a "17-site" task-storage pattern including `EntitlementService`
×2, `StoreKitService`, and `AuthKit SessionManager`. On the pinned base
(`22da44d`) those counts are **stale**: current product `Sources` hold `19`
`nonisolated(unsafe)` (pre-audit) and `33` `@unchecked Sendable`, and the
listed Paywall/Auth "sites" had **already been remediated** to non-hatch,
already-safe forms (see the "Already-safe" note below). The concrete,
still-present escape-hatch defect was the **13** `nonisolated(unsafe) var …Task`
task-storage sites in `EngagementFeature` (×11) and `PaywallFeature` (×2); those
are what this WP replaced. Grep-verified: zero `nonisolated(unsafe) …Task<…>`
remain in `EngagementFeature`, `PaywallFeature`, or `AuthKit`.

---

## REPLACED — task-storage hatches routed through `CoreKit.TaskSlot`

`nonisolated(unsafe) private var …Task: Task<Void, Never>?` + a manual
cancel-on-`deinit`, replaced by a `CoreKit.TaskSlot` whose `isolated deinit`
cancels on the main actor. Behavior preserved exactly: cancel+replace sites use
`slot.start(_:)`; the two single-flight listeners keep their guard via
`slot.isRunning`. These sites **no longer exist**.

| Former location | Task | Disposition |
|---|---|---|
| `EngagementFeature/…/Dashboard/DashboardModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/SeasonalEvent/SeasonalEventModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/SeasonalEvent/SeasonalEventModel.swift` | `countdownTask` | REPLACED → `countdownSlot` |
| `EngagementFeature/…/FlowPoints/FlowPointsModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/FlowPoints/FlowPointsModel.swift` | `shopTask` | REPLACED → `shopSlot` |
| `EngagementFeature/…/Journeys/JourneyDetailModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/Journeys/JourneysModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/Streak/StreakModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/DailyGoal/DailyGoalModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/Badges/BadgesModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `EngagementFeature/…/Tier/TierModel.swift` | `loadTask` | REPLACED → `loadSlot` |
| `PaywallFeature/…/PaywallModel.swift` | `entitlementListenerTask` | REPLACED → `entitlementListenerSlot` (single-flight) |
| `PaywallFeature/…/SubscriptionManagementModel.swift` | `messageListenerTask` | REPLACED → `messageListenerSlot` (single-flight) |

**Coverage:** `CoreKit/Tests/…/TaskSlotTests.swift` (holder: rapid re-trigger
leaves exactly one live task, prior task observes cancellation, cancellation is
never surfaced as failure, `deinit` cancels) +
`EngagementFeature/Tests/…/TierModelTests.swift` "TierModel rapid re-trigger"
(model integration: re-trigger cancels the prior in-flight fetch). Both
deterministic (AsyncStream gates + cancellation-sensitive sleep; no sleep-based
racing).

### Already-safe (not hatches; not replaced)

The following task-holders the plan named are **already safe** and were left as
is (replacing them would remove behavior or is isolation-incompatible):

- `PaywallFeature/EntitlementService.swift` — `Mutex<EntitlementServiceTasks>`
  (three tasks) with lifecycle snapshot + start-count tracking that is
  unit-tested. No `nonisolated(unsafe)`/`@unchecked`.
- `PaywallFeature/StoreKitService.swift` — a non-`@MainActor` `actor` holding
  `Mutex<Task<Void, Never>?>`. `TaskSlot` is `@MainActor` and cannot live inside
  an actor; the actor is already race-free.
- `AuthKit/SessionManager.swift` — `restorationTask` is `@ObservationIgnored`,
  fully main-actor isolated, cancelled by an `isolated deinit`. Not a hatch.
- `EngagementFeature/Notebook/NotebookModel.swift`,
  `EngagementFeature/Notebook/SavedBooksModel.swift` — `private var loadTask`
  (coalescing single-flight that returns the in-flight task). Main-actor
  isolated; not a hatch.

---

## KEEP — inventory of remaining hatches (39)

Disposition `KEEP` = a legitimate, documented invariant. `✎` = invariant
comment added/confirmed by this WP (write-root packages).

### CoreKit — write root ✎

| Location | Why it exists | Disposition |
|---|---|---|
| `AppError.swift` | `AppError` value carries an immutable captured `Error` in `.decoding` | KEEP ✎ — all payloads value/immutable; never mutated |
| `Crash/SentryCrashReporter.swift` | Wraps thread-safe `SentrySDK` | KEEP ✎ — no mutable stored state |
| `Crash/MetricKitCrashSubscriber.swift` | `NSObject` MetricKit subscriber | KEEP ✎ — immutable `let`s; callbacks serial |
| `Review/ReviewPromptVersionStore.swift` (`InMemoryReviewPromptVersionStore`) | In-memory store for tests/previews | KEEP ✎ — `storedVersion` guarded by `NSLock` |
| `Reachability/ReachabilityService.swift` | `@Observable` bridging `NWPathMonitor` | KEEP ✎ — `isConnected` main-actor; `isConnectedSync` reads monitor's thread-safe path |
| `BackgroundSync/BackgroundSyncCoordinator.swift` (`AppRefreshTaskBox`) | Cross-actor box for a BG task | KEEP ✎ — immutable `let task`; wrapped task's mutation points thread-safe |
| `BackgroundSync/BackgroundSyncCoordinator.swift` (`ProcessingTaskBox`) | Cross-actor box for a BG task | KEEP ✎ — immutable `let task` |
| `BackgroundSync/BackgroundSyncCoordinator.swift` (`appRefreshIdentifier`) | BG identifier constant | KEEP ✎ — immutable constant `let`; read-only |
| `BackgroundSync/BackgroundSyncCoordinator.swift` (`processingIdentifier`) | BG identifier constant | KEEP ✎ — immutable constant `let`; read-only |
| `BackgroundSync/BackgroundSyncCoordinator.swift` (`bgTasksRegistered`) | Launch-time idempotency latch | KEEP ✎ — written once at launch on main; never concurrent |

### EngagementFeature — write root ✎

| Location | Why it exists | Disposition |
|---|---|---|
| `Notebook/NotebookEntryRowView.swift` (`rowDateFormatter`) | Shared ISO-8601 formatter | KEEP ✎ — configured once, never mutated; formatters safe for concurrent reads |
| `Preview/PreviewSupport.swift` (`PreviewAPIClient`) | Preview/fixture API client | KEEP ✎ — sole property is an immutable `@Sendable` handler |
| `Notebook/NotebookPreviewSupport.swift` (`NotebookPreviewAPIClient`) | Preview/fixture API client | KEEP ✎ — immutable `let` fixtures |
| `Commitments/CommitmentsPreviewSupport.swift` (`PreviewCommitmentAPIClient`) | Preview/fixture API client | KEEP ✎ — immutable `let` fixtures |

### AuthKit — write root ✎

| Location | Why it exists | Disposition |
|---|---|---|
| `SessionManager+BGTask.swift` (`BGAppRefreshTask: @unchecked Sendable`) | ObjC BG task designed for cross-thread use | KEEP ✎ — no client-mutable state beyond thread-safe callbacks |
| `SessionManager+BGTask.swift` (`bgRefreshRegistered`) | Launch-time idempotency latch | KEEP ✎ — written once at launch on main; never concurrent |

### PaywallFeature — write root

No `nonisolated(unsafe)` / `@unchecked Sendable` remain after this audit (both
former task hatches REPLACED; `EntitlementService`/`StoreKitService` use `Mutex`
/ actor isolation).

### Other packages — KEEP (documented; invariant comment owned by package)

These are outside this WP's write roots. Each is a legitimate, already-safe
pattern (value type, lock-guarded state, ObjC/system delegate bridge, or a
`Fake*`/`Spy*`/`Preview*` shipped in `Sources` for previews/tests). Refreshing
their `// concurrency-invariant:` annotations is deferred to the owner.

| Location | Kind | Disposition |
|---|---|---|
| `AppFeature/AppDelegate.swift` | `UIApplicationDelegate` (main-thread) | KEEP — UIKit delegate, main-thread only |
| `AppFeature/QuickActions/QuickActionBridge.swift` | Main-actor bridge | KEEP — accesses `@MainActor` state on main |
| `AppFeature/ReviewPromptWiring.swift` (`KeyValueReviewPromptVersionStore`) | `KeyValueStore` wrapper | KEEP — wraps thread-safe store |
| `LibraryFeature/Artwork/BookArtworkLoader.swift` (`BookArtworkTransport`) | `URLSession` transport | KEEP — ObjC/session bridge |
| `LibraryFeature/Artwork/BookArtworkLoader.swift` (`BookArtworkSessionDelegate`) | `URLSessionDataDelegate` | KEEP — session delegate bridge |
| `NotificationsFeature/PushNotificationHandler.swift` (`PushRoutingBridge`) | Main-actor routing bridge | KEEP — routes on main actor |
| `NotificationsFeature/NotificationSchedulingCenter.swift` (`SpyNotificationCenter`) | Test spy in Sources | KEEP — test-support |
| `NotificationsFeature/LocalNotificationScheduler.swift` (`FixedNotificationClock`) | Test clock in Sources | KEEP — test-support |
| `NotificationsFeature/NotificationPreferencesRepository.swift` (`FakeNotificationPreferencesRepository`) | Fake repo in Sources | KEEP — test/preview-support |
| `NotificationsFeature/DeviceRegistrationRepository.swift` (`FakeDeviceRegistrationRepository`) | Fake repo in Sources | KEEP — test/preview-support |
| `NotificationsFeature/NotificationInboxRepository.swift` (`NotificationInboxCache`) | Value cache | KEEP — value type |
| `NotificationsFeature/NotificationInboxRepository.swift` (`FakeNotificationInboxRepository`) | Fake repo in Sources | KEEP — test/preview-support |
| `NotificationsFeature/NotificationsPreviewSupport.swift` (`PreviewNotificationAuthorizer`) | Preview helper | KEEP — preview-support |
| `Persistence/DailyGoalStore.swift` (`DailyGoalStore`) | Shared store | KEEP — internal synchronization |
| `Persistence/ExtensionOutbox.swift` (`ExtensionOutbox`) | Value struct over UserDefaults | KEEP — value type; store thread-safe |
| `Persistence/SharedStateReader.swift` (`SharedStateReader`) | Value struct over UserDefaults | KEEP — UserDefaults thread-safe |
| `Persistence/TokenStore.swift` (`InMemoryTokenStore`) | In-memory token store | KEEP — lock/serialized (test/support) |
| `Persistence/Keychain.swift` (`InMemoryKeychain`) | In-memory keychain | KEEP — lock/serialized (test/support) |
| `ReaderFeature/Repository/FakeReaderRepository.swift` (`FakeReaderRepository`) | Fake repo in Sources | KEEP — test/preview-support |
| `SettingsFeature/SettingsRepository.swift` (`FakeSettingsRepository`) | Fake repo in Sources | KEEP — test/preview-support |
| `SocialFeature/Safety/NudgeRateLimiter.swift` (`NudgeRateLimiter`) | Rate limiter | KEEP — internal synchronization |
| `SyncEngine/SyncStatus.swift` (`SyncStatus`) | Main-actor-observed status | KEEP — reads on `@MainActor`; documented in file |
| `AIFeature/Audio/AudioPlayer.swift` (`timeObserverToken`) | AVPlayer time-observer token reachable from `deinit` | KEEP — owned by **WP-AUDIO-02** (observer-balance guard); out of this WP's scope |

> Note: `AIFeature`, `Networking`, and `SyncEngine` clock seams are explicitly
> out of this WP's scope (owned by WP-AUDIO-02 / WP-NET-02 / WP-SYNC-03).

## Addendum — WP-PRIV-02 (2026-07-24)

| Location | Hatch | Disposition |
|---|---|---|
| `Packages/CoreKit/Sources/CoreKit/Privacy/PrivacySettingsService.swift` (`UserDefaultsAnalyticsConsentStore`) | `@unchecked Sendable` | KEEP — invariant documented at the declaration: wraps thread-safe `UserDefaults` only, no other mutable state; mirrors the repository's `SharedStateReader` pattern. Baseline 39 → 40 in the same change per ratchet policy. |
