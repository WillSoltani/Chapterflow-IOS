import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// MARK: - WP-NAV-02 — Exact typed destination replay
//
// Entry-point audit ("current route catalog", D2-NAV-IA =
// PRESERVE_CURRENT_IA_CURRENT_ROUTE_CATALOG_ONLY). Every live entry point and
// the FULL typed route it must replay — identity preserved, not a bare tab
// switch (AGENTS §15). The last column names the exactly-once guarantee.
//
// | # | Entry point                   | Handler / mechanism                                                                      | Typed route (identity)                                                          | Replay-once source                                     |
// |---|-------------------------------|-----------------------------------------------------------------------------------------|---------------------------------------------------------------------------------|--------------------------------------------------------|
// | 1 | Custom-scheme deep link       | onOpenURL → AppModel.handle(url:) → DeepLink → AppRouter.handle → AppNavigationRequest    | book/chapter/review/pair/notifications/paywall (gift/ref: .unknown, OD-11)       | pending-request consume; replayPendingNavigationRequest |
// | 2 | Universal Link                | onContinueUserActivity(NSUserActivityTypeBrowsingWeb) → handle(url:)                     | same typed pipeline as #1                                                        | same as #1                                             |
// | 3 | Spotlight item                | onContinueUserActivity(CSSearchableItemActionType) → id URL → handle(url:)               | same typed pipeline as #1                                                        | same as #1                                             |
// | 4 | Push-notification tap         | PushRoutingBridge.onNotificationTapped → handle(url:)                                    | same typed pipeline as #1                                                        | same as #1                                             |
// | 5 | Handoff (iOS→iOS + web cont.) | onContinueUserActivity(HandoffActivityType.reading) → handleHandoff → pendingHandoffFlow  | ReadingFlow(bookId, chapter, variant)                                           | takePresentableHandoffFlow (queue + replay-once) ★FIX  |
// | 6 | Quick actions                 | QuickActionSceneDelegate → QuickActionBridge → consumeQuickAction() on the activation seam | continue→owned chapter, else .library(.personal) (WP-ID-01B); reviews→.review   | consume-and-clear of pendingShortcutType on scenePhase .active + startRootServices ★FIX |
// | 7 | App Intents (openApp)         | IntentActionStore.pendingRoute / pendingAudioPlay → handle(intentRoute:) → AppRouter | StartReview→.review; StartDaily/Audio→.library(scope:.personal); audio=AudioPlayRequest | consumePendingIntentRoute on startRootServices (cold: .onChange never delivers a pre-render value) ★FIX + store cleared before dispatch (AppRootView.onChange) + pending-request replay |
// | 7b| Legacy App Group flags        | none ship: the Siri reading-time logger and the Reading Focus filter were deleted          | legacy reading-minutes / focus flag (not a navigation)                          | consumePendingReadingMinutes (preserve-and-log) + consumeFocusFilter (mirror) on scenePhase .active + startRootServices ★FIX |
// | 8 | journey(id) / event(id) link  | AppRouter.handle default → safe tab fallback (.home)                                     | NO current-catalog destination — JourneyDetailView is UNMOUNTED (no by-id route)  | tab select only — see note below                       |
// | 9 | Unknown / malformed URL       | DeepLink(url:) == nil, or DeepLink.unknown → AppRouter.handle `break`                    | none — no-op                                                                     | safe degrade: no crash, no wrong screen                |
//
// Row 8 scope note (STALE_REPLAN, G-2): `chapterflow://journey/{id}` and
// `event/{id}` carry an id but the current route catalog has no reachable
// journey/event detail destination — `JourneyDetailView` exists but is mounted
// nowhere in the live tab tree, and there is no by-id route. Exact-detail replay
// would require a new mount + a journey-detail-by-id route = NEW IA, which
// D2-NAV-IA (PRESERVE_CURRENT_IA_CURRENT_ROUTE_CATALOG_ONLY) forbids. The safe
// tab fallback (.home) is preserved; residual CF2-005 exact-journey replay is
// routed to a successor package (mount + repository-backed by-id route).
//
// Red proof owned here: entry #5. Handoff bypassed the auth-gated queue: on a
// cold launch or while signed out, its typed identity was cleared before the
// scope check (AppRootView) and never replayed — one live entry point that
// replayed ZERO times instead of exactly once. Fixed via a testable router seam
// (AppRouter.takePresentableHandoffFlow) that keeps the flow queued until scope
// is active and hands it back exactly once.
//
// Continuation round (entries #6, #7b-focus): the consumers existed and were
// unit-tested, but NO production code path invoked them — the scenePhase .active
// branch and AppModel.startRootServices() both omitted consumeQuickAction() and
// consumeFocusFilter(). Two more "live" entry points replayed ZERO times in
// production (only tests called the consumers). Fixed by wiring both consumers
// into the activation seam: startRootServices() (cold-launch first render, since
// the scenePhase change never fires for the initial .active value) AND the
// scenePhase .active branch (every foreground). Each consumer is
// consume-and-clear (quick action) or an idempotent state mirror (focus flag),
// so a repeated activation cannot double-replay. See ActivationSeamReplayTests.

@Suite("WP-NAV-02 — exact Handoff destination replay")
@MainActor
struct HandoffReplayTests {

    // Red proof + FR-1 / relaunch / cold launch: a Handoff arriving before the
    // private scope is active must be queued (not dropped) and replay exactly
    // once when scope activates.
    @Test("cold-launch / relaunch Handoff is queued pre-scope, then replays exactly once")
    func coldLaunchHandoffQueuedThenReplaysOnce() async throws {
        let (model, session) = makeSignedOutRouteModel()
        model.handleHandoff(bookId: "b-cold", chapterNumber: 4, variantFamilyRaw: "EMH")

        // Pre-scope: nothing to present yet, but the typed identity MUST survive.
        #expect(!model.hasActiveMatchingSessionScope)
        #expect(model.takePresentableHandoffFlow() == nil)
        #expect(model.pendingHandoffFlow?.bookId == "b-cold")       // still queued
        #expect(model.pendingHandoffFlow?.chapterNumber == 4)

        // Scope becomes active (sign-in / relaunch completing bootstrap).
        try await activate(model: model, session: session, subject: "cold-user")
        let presented = model.takePresentableHandoffFlow()
        #expect(presented?.bookId == "b-cold")
        #expect(presented?.chapterNumber == 4)
        #expect(presented?.variantFamily == .emh)

        // Repeated action / repeated sign-in cannot replay it twice.
        #expect(model.takePresentableHandoffFlow() == nil)
        #expect(model.pendingHandoffFlow == nil)
    }

    // FR-1 warm path: with scope already active, a Handoff presents immediately
    // and exactly once.
    @Test("warm Handoff presents immediately and exactly once")
    func warmHandoffPresentsOnce() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "warm-user")

        model.handleHandoff(bookId: "b-warm", chapterNumber: 9, variantFamilyRaw: nil)
        let presented = model.takePresentableHandoffFlow()
        #expect(presented?.bookId == "b-warm")
        #expect(presented?.chapterNumber == 9)
        #expect(presented?.variantFamily == .emh)   // nil variant safe-defaults

        #expect(model.takePresentableHandoffFlow() == nil)
    }

    // FR-2 / EC-3 (authentication expiry, account A→sign out→B): a Handoff queued
    // before authority is torn down on sign-out and never replays for account B.
    @Test("account A→sign out→B: a queued Handoff is torn down and never replays for B")
    func queuedHandoffTornDownOnSignOut() async throws {
        let (model, session) = makeSignedOutRouteModel()
        model.handleHandoff(bookId: "b-accountA", chapterNumber: 2, variantFamilyRaw: "EMH")
        #expect(model.pendingHandoffFlow?.bookId == "b-accountA")   // queued pre-scope

        try await activate(model: model, session: session, subject: "account-a")
        await model.signOut()                                       // teardown wipes the queue
        #expect(model.pendingHandoffFlow == nil)

        try await activate(model: model, session: session, subject: "account-b")
        #expect(model.takePresentableHandoffFlow() == nil)          // B inherits nothing
    }
}

// MARK: - WP-NAV-02 — unknown / malformed destination degrades safely

@Suite("WP-NAV-02 — unknown destination safe degrade")
@MainActor
struct UnknownDestinationTests {

    // EC-1 / FR-3: an unrecognized or malformed link must not crash and must not
    // land on a wrong typed screen — no navigation mutation occurs.
    @Test("unknown and malformed links do not mutate navigation")
    func unknownLinksAreInert() throws {
        let (model, _) = makeSignedOutRouteModel()
        let before = model.selectedTab

        model.handle(deepLink: .unknown(try #require(URL(string: "chapterflow://not-a-real-destination"))))
        model.handle(url: try #require(URL(string: "https://evil.example.com/book/x")))   // wrong domain → nil
        model.handle(url: try #require(URL(string: "chapterflow://book")))                // missing id → .unknown

        #expect(model.selectedTab == before)
        #expect(model.pendingNavigationRequest == nil)
        #expect(model.pendingHandoffFlow == nil)
        #expect(!model.showAuthGate)
    }
}

// MARK: - WP-NAV-02 — activation-seam intent replay (entries #6 + #7b-focus)
//
// Red proof for the continuation round. At HEAD 1cdeb00 the quick-action and
// Reading-Focus-filter consumers were wired to NOTHING in production: the
// scenePhase .active branch and `AppModel.startRootServices()` both omitted
// them, so these two live entry points replayed ZERO times outside tests. The
// focus-filter test below drives the real cold-launch seam
// (`startRootServices()`) and fails at HEAD because the seam never called
// `consumeFocusFilter()`.
//
// Since CL-106 no ChapterFlow Focus filter writes the flag; the tests below
// seed it directly and pin only that the seam still mirrors it.
//
// `.serialized`: these tests read/write the shared App Group defaults suite
// (`AppGroup.identifier`) — no other suite touches the focus key, so serializing
// within this suite is sufficient isolation under `--parallel`.

@Suite("WP-NAV-02 — activation-seam intent replay", .serialized)
@MainActor
struct ActivationSeamReplayTests {

    // Red proof (macOS/AppFeature lane): the cold-launch activation seam must
    // consume the Reading Focus filter. At HEAD `startRootServices()` never
    // called `consumeFocusFilter()`, so `isReadingFocusActive` stayed false for
    // the whole session no matter the device Focus state.
    @Test("startRootServices consumes the Reading Focus filter on cold launch")
    func focusFilterReplaysThroughColdLaunchSeam() async {
        let defaults = UserDefaults(suiteName: AppGroup.identifier)
        defaults?.set(true, forKey: FocusFilterKeys.isReadingFocusActive)
        defer { defaults?.removeObject(forKey: FocusFilterKeys.isReadingFocusActive) }

        let model = makeTestAppModel()
        #expect(!model.isReadingFocusActive)      // nothing consumed yet

        model.startRootServices()                 // production cold-launch seam
        #expect(model.isReadingFocusActive)       // FAILS at HEAD — seam skipped the consumer

        // Double activation (a later foreground `.active`) re-reads the same flag
        // and must not corrupt the mirrored state.
        model.consumeFocusFilter()
        #expect(model.isReadingFocusActive)
    }

    // A→B teardown / EC-3: the Reading Focus flag is a device-level OS Focus
    // state, not account-private. After A signs out and B signs in, the seam must
    // reflect the CURRENT device flag, never a stale account-A value.
    @Test("focus filter reflects current device state across account A→B")
    func focusFilterNotStaleAcrossAccountSwitch() async throws {
        let defaults = UserDefaults(suiteName: AppGroup.identifier)
        defer { defaults?.removeObject(forKey: FocusFilterKeys.isReadingFocusActive) }
        let (model, session) = makeSignedOutRouteModel()

        defaults?.set(true, forKey: FocusFilterKeys.isReadingFocusActive)
        try await activate(model: model, session: session, subject: "focus-a")
        model.consumeFocusFilter()
        #expect(model.isReadingFocusActive)

        await model.signOut()
        defaults?.set(false, forKey: FocusFilterKeys.isReadingFocusActive)  // device Focus turned off
        try await activate(model: model, session: session, subject: "focus-b")
        model.consumeFocusFilter()
        #expect(!model.isReadingFocusActive)      // B sees current device state, not stale A
    }

    // Quick actions route through `QuickActionBridge`, which is UIKit-only, so
    // these run on the UIKit-backed lanes (not the macOS `swift test` lane where
    // `consumeQuickAction()` compiles to a no-op). They prove the same seam wiring
    // for entry #6: exactly-once replay + A→B teardown safety.
    #if canImport(UIKit)
    @Test("startRootServices replays a pending quick action exactly once")
    func quickActionReplaysThroughColdLaunchSeamOnce() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "qa-seam")
        QuickActionBridge.shared.pendingShortcutType = QuickActionBridge.ShortcutType.reviews
        #expect(model.selectedTab == .home)

        model.startRootServices()                                       // production cold-launch seam
        #expect(QuickActionBridge.shared.pendingShortcutType == nil)    // consumed-and-cleared
        #expect(model.selectedTab == .reviews)                          // FAILS at HEAD — seam skipped it

        // Double activation: a later foreground `.active` finds an empty bridge.
        model.selectedTab = .home
        model.consumeQuickAction()
        #expect(model.selectedTab == .home)                             // no double replay
        QuickActionBridge.shared.pendingShortcutType = nil
    }

    @Test("account A→sign out→B: a consumed quick action never re-routes for B")
    func quickActionTornDownAcrossAccountSwitch() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "qa-a")
        QuickActionBridge.shared.pendingShortcutType = QuickActionBridge.ShortcutType.reviews
        model.consumeQuickAction()
        #expect(model.selectedTab == .reviews)
        #expect(QuickActionBridge.shared.pendingShortcutType == nil)

        await model.signOut()
        try await activate(model: model, session: session, subject: "qa-b")
        model.selectedTab = .home
        model.consumeQuickAction()                                      // bridge empty → B inherits nothing
        #expect(model.selectedTab == .home)
        QuickActionBridge.shared.pendingShortcutType = nil
    }
    #endif
}
