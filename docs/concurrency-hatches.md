# Concurrency escape-hatch inventory

Tracks every `nonisolated(unsafe)` and `@unchecked Sendable` in **product
source** — every package's `Sources` *and* the app host, widget and extension
targets (test targets under `Tests/` are out of scope). Produced by
**WP-CONC-AUDIT-01**.

- **Baseline (product source, non-comment):** `46`
  (`9` × `nonisolated(unsafe)` + `37` × `@unchecked Sendable`).
  Enforced by `scripts/concurrency-ratchet.sh` against
  `scripts/concurrency-hatches-baseline.txt`; the lane fails on any increase.
  Of those, `40` are in `Packages/*/Sources` and `6` are in the Xcode targets
  the earlier ratchet did not look at.
- **Also enforced, and NOT ratcheted:** zero `nonisolated(unsafe)` task
  storage. A ratchet on the total cannot pin that on its own — retiring some
  other hatch makes room for a new task hatch under the same number — so the
  pattern is forbidden outright by the same script.
- **Pre-audit count:** `52` (`19` × `nonisolated(unsafe)` + `33` ×
  `@unchecked Sendable`) in `Packages/*/Sources`. This audit **removed 13**
  `nonisolated(unsafe)` task-storage hatches by routing them through one shared
  holder.
- Per AGENTS.md §9, a **KEEP** hatch should carry a `// concurrency-invariant:`
  comment at its declaration. Measured, not assumed: **17** of the 46 carry that
  literal annotation, **25** carry an equivalent prose rationale instead, and
  **4** carry no comment at all (named in the close-out section below). Hatches
  in this audit's four write roots (`CoreKit`, `EngagementFeature`,
  `PaywallFeature`, `AuthKit`) had the annotation added or confirmed by this WP.
  Annotating the rest means editing a dozen other packages, which is outside
  this WP's write scope; all 46 are inventoried here regardless.

## Counting method

The ratchet counts lines that match `nonisolated(unsafe)` or `@unchecked
Sendable`, **excluding comment-only lines** (so documentation and the mandatory
`// concurrency-invariant:` annotations are never miscounted). A trailing
comment on a real declaration line still counts.

It reads these roots:

| Root | What it is |
|---|---|
| `Packages/*/Sources` | every local Swift package's product target |
| `ChapterFlow` | the app host, including `LiveActivities/` |
| `ChapterflowWidgets` | widgets and Live Activity presentations |
| `SharedExtensionKit` | extension-safe shared sources |
| `NotificationService`, `NotificationContent`, `ShareExtension`, `ActionExtension` | the four app extensions |

The Xcode-target roots were added by this WP's close-out. They are product code
— the project compiles them into the shipped binary — but no `Packages/*` glob
reaches them, so six hatches sat outside both the count and this inventory. A
root that stops existing (a renamed target) makes the script exit non-zero
rather than quietly count zero for it.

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
- `EngagementFeature/Notebook/NotebookModel.swift` — `private var loadTask`
  (coalescing single-flight that returns the in-flight task). Main-actor
  isolated; not a hatch.

---

## KEEP — inventory of remaining hatches (46)

`40` in `Packages/*/Sources` — 39 in the per-package tables below, plus the
one added by the WP-PRIV-02 addendum at the end — and `6` in the Xcode targets,
in their own section after them.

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
| `AIFeature/Audio/AudioPlayer.swift` (`timeObserverToken`) | AVPlayer time-observer token reachable from `deinit` | KEEP — the token must be reachable from a nonisolated `deinit` or AVFoundation traps on a live observer. The balance it depends on is now pinned by `AudioObserverBalanceTests` (see the close-out below) |

> Note: the `Networking` and `SyncEngine` clock seams are out of this WP's
> scope (owned by WP-NET-02 / WP-SYNC-03). `AIFeature`'s time-observer token was
> too, until this WP's close-out took the PR #105 balance guard that
> acceptance 3 asks for; the hatch itself stays.

### App, widget and extension targets — KEEP

Product code outside `Packages/`, brought under the ratchet and inventoried by
this WP's close-out. None is a task-storage hatch.

| Location | Why it exists | Disposition |
|---|---|---|
| `ChapterFlow/TestSupport/CFStubURLProtocol.swift` (`CFStubURLProtocol`) | `URLProtocol` subclass — an ObjC class URLSession instantiates and calls back on its own threads, so it cannot be an actor. `#if DEBUG` only | KEEP — documented at the declaration: `lifecycle` and `delayedDelivery` are the only mutable state and every access holds `stateLock` |
| `ChapterFlow/TestSupport/CFStubURLProtocol.swift` (`DelayedDeliveryOperation`) | Holds one scheduled stub delivery for the protocol above | KEEP — no mutable state at all: a `weak` owner plus two immutable `let`s |
| `ChapterflowWidgets/ReadingSessionLiveActivity.swift` (`sampleReadingAttributes`) | `#if DEBUG` `#Preview` fixture | KEEP — immutable `let` of an explicitly `Sendable` value type, never written, never shipped in release |
| `ChapterflowWidgets/ReadingSessionLiveActivity.swift` (`sampleAudioAttributes`) | `#if DEBUG` `#Preview` fixture | KEEP — as above |
| `ChapterflowWidgets/StreakAtRiskLiveActivity.swift` (`sampleStreakAttributes`) | `#if DEBUG` `#Preview` fixture | KEEP — as above |
| `NotificationService/NotificationServiceExtension.swift` (`NotificationServiceExtension`) | `UNNotificationServiceExtension` subclass — an ObjC entry point the system constructs and calls | KEEP — already carries a `// concurrency-invariant:` comment: `contentHandler`, `bestAttemptContent` and `gate` are touched only under `lock` (the fetch completes on a pool thread); `fetchTask` is touched only from `didReceive`/`serviceExtensionTimeWillExpire`, which the system calls on one queue |

> `fetchTask` above is a task field inside an `@unchecked Sendable` class, not
> a `nonisolated(unsafe)` variable, so the task-storage guard does not reach it
> and should not: its safety rests on the system's per-instance serialisation of
> the two extension callbacks, which is stated at the declaration.

> **Removal candidate, deliberately not attempted here.** The three
> `#if DEBUG` preview globals annotate types that are *already* declared
> `Sendable` (`ReadingSessionAttributes`, `StreakAtRiskAttributes`), so the
> opt-out reads as unnecessary. Deleting it is a three-word change — and it is
> only verifiable by compiling the widget extension, which no `swift test` lane
> in this package builds. Guessing at it would risk a red widget target for a
> cosmetic gain, so the hatches are documented and ratcheted instead, and the
> removal is left to a package that already runs an Xcode build of that target.

## Addendum — WP-PRIV-02 (2026-07-24)

| Location | Hatch | Disposition |
|---|---|---|
| `Packages/CoreKit/Sources/CoreKit/Privacy/PrivacySettingsService.swift` (`UserDefaultsAnalyticsConsentStore`) | `@unchecked Sendable` | KEEP — invariant documented at the declaration: wraps thread-safe `UserDefaults` only, no other mutable state; mirrors the repository's `SharedStateReader` pattern. Baseline 39 → 40 in the same change per ratchet policy. |

---

## Verification — WP-CONC-AUDIT-01 close-out (2026-08-26)

The package was substantially delivered by earlier campaign work. This pass
audited it against the three acceptance criteria on integration base
`e833198`, closed the gaps that were real, and records below what was already
true so the claim can be checked rather than believed.

### Acceptance 1 — every hatch inventoried, with an invariant

**MET, after two corrections.**

- Counted set: `46` (measured, non-comment). Every one has a row in this file.
  Verify with `scripts/concurrency-ratchet.sh --print` and the tables above.
- *Correction A:* the header claimed a baseline of `39` (`6` + `33`). The
  committed baseline had been `40` since WP-PRIV-02 and the split was `6` + `34`.
  The doc now states what the tree holds.
- *Correction B:* the count and this inventory covered `Packages/*/Sources`
  only. Six hatches in the app host, widget and notification-service targets
  were in neither. They are now inventoried above and inside the ratchet.
- No row describes a hatch that no longer exists: the `REPLACED` table is
  explicitly a record of sites that are gone, and every `KEEP` row was matched
  against a measured grep line.

### Acceptance 2 — zero `nonisolated(unsafe) var …Task`

**MET, and now pinned.**

- Measured: zero, across all product source roots.
- It was NOT pinned before this pass. The ratchet forbids an *increase in the
  total*, which a reintroduced task hatch can slip under by displacing some
  other retired hatch. The script now also fails outright on the pattern, in
  both the forms it takes (a variable NAMED `…Task`/`…Tasks`, and a variable
  TYPED `Task<…>`), and reports both verdicts in one run rather than stopping
  at the first.
- The guard is deliberately narrow: `AudioPlayer`'s
  `nonisolated(unsafe) var timeObserverToken: Any?` is a token, not a task, and
  does not trip it. Proven by injecting both hatch forms alongside the token
  and watching only the two tasks be named.

### Acceptance 3 — cancellation regression tests

**MET.** Two of the five rows below were already covered by earlier packages;
the citations are given so nobody re-implements them.

| Surface | Status | Evidence |
|---|---|---|
| The shared holder itself | ALREADY COVERED | `CoreKit/Tests/CoreKitTests/TaskSlotTests.swift` — 6 tests: re-trigger leaves exactly one live task, the prior task observes cancellation, the replacement is not spuriously cancelled, `deinit` cancels |
| Tier refresh re-trigger | ALREADY COVERED | `EngagementFeature/Tests/…/TierModelTests.swift` suite "TierModel rapid re-trigger" — "re-triggering load cancels the prior in-flight fetch" |
| Entitlement listen | ADDED | `PaywallFeature/Tests/…/EntitlementListenerCancellationTests.swift`. `startListening()` had no test caller at all; the suite pins the single-flight guard and the slot's teardown |
| Auth event stream | ADDED | `AuthKit/Tests/…/RestorationSupersessionTests.swift`. AuthKit covered supersession of the *refresh flight*; restoration reaches session state by its own path and was unexercised |
| AVPlayer observer balance (PR #105) | ADDED | `AIFeature/Tests/…/AudioObserverBalanceTests.swift`. `AudioPlayer` now counts the balance, because the token is `Any` — presence was observable, count was not |

Each added test was checked against an injected regression: removing the
paywall single-flight guard, un-slotting the paywall listener, stripping the
restoration generation guards, and removing the observer bind guard and the
teardown release each turn the corresponding assertion red. The un-slotted
listener fails on the wait's own deadline in 5 s; `.timeLimit` alone would not
have caught it, because a `withCheckedContinuation` does not answer
cancellation.

### Annotation coverage — measured

Acceptance 1 asks for a documented invariant per hatch. Both halves were
measured rather than assumed:

| | Count |
|---|---|
| Literal `// concurrency-invariant:` at the declaration | 17 |
| Equivalent prose rationale at the declaration | 25 |
| **No comment at all** | **4** |
| Row in this inventory | 46 / 46 |

The four with nothing, and the package that owns each:

- `LibraryFeature/Artwork/BookArtworkLoader.swift` — `BookArtworkTransport`
- `LibraryFeature/Artwork/BookArtworkLoader.swift` — `BookArtworkSessionDelegate`
- `ChapterFlow/TestSupport/CFStubURLProtocol.swift` — `DelayedDeliveryOperation`
- `ChapterflowWidgets/ReadingSessionLiveActivity.swift` — `sampleAudioAttributes`

Each has a disposition row above. Annotating them in place means editing
`LibraryFeature`, the app host and the widget target, none of which is a write
root for this package — so the gap is named here rather than papered over.

### Known gap, not closed here

**No GitHub Actions workflow runs this ratchet.** Acceptance 1 asks for a "CI
grep lane". `scripts/concurrency-ratchet.sh` is invoked by no workflow — and
neither is any other guard script in `scripts/` (`design-lint.sh`,
`perf-budget.sh`, `xcui-concurrency-ratchet.sh`, `accessibility-matrix.sh`, …).
They are agent-run and local-run lanes today. That is a repo-wide wiring
decision affecting eight or more scripts, not a fact about this package, and
`.github/` is outside this package's write roots — so it is reported rather
than changed unilaterally. Until it is wired, the ratchet catches a new hatch
only when someone runs it.
