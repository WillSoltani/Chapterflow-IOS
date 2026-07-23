import CoreKit
import Foundation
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
// | 1 | Custom-scheme deep link       | onOpenURL → AppModel.handle(url:) → DeepLink → AppRouter.handle → AppNavigationRequest    | book/chapter/review/pair/gift/ref/notifications/paywall                          | pending-request consume; replayPendingNavigationRequest |
// | 2 | Universal Link                | onContinueUserActivity(NSUserActivityTypeBrowsingWeb) → handle(url:)                     | same typed pipeline as #1                                                        | same as #1                                             |
// | 3 | Spotlight item                | onContinueUserActivity(CSSearchableItemActionType) → id URL → handle(url:)               | same typed pipeline as #1                                                        | same as #1                                             |
// | 4 | Push-notification tap         | PushRoutingBridge.onNotificationTapped → handle(url:)                                    | same typed pipeline as #1                                                        | same as #1                                             |
// | 5 | Handoff (iOS→iOS + web cont.) | onContinueUserActivity(HandoffActivityType.reading) → handleHandoff → pendingHandoffFlow  | ReadingFlow(bookId, chapter, variant)                                           | takePresentableHandoffFlow (queue + replay-once) ★FIX  |
// | 6 | Quick actions                 | QuickActionBridge + consumeQuickAction()                                                 | continue→.library (neutral, WP-ID-01B); reviews→.review; ask→.engagement          | single consume-and-clear of pendingShortcutType        |
// | 7 | App Intents (openApp)         | IntentActionStore.pendingDeepLink / pendingAudioPlay → handle(deepLink:) / audio         | StartReview→.review; StartDaily/Audio→neutral library; audio=AudioPlayRequest     | store cleared before dispatch (AppRootView.onChange)   |
// | 7b| App Intents (inline)          | LogDailyReading / ReadingFocusFilter → App Group UserDefaults (IntentKeys)               | reading-minutes / focus flag (not a navigation)                                 | consumePendingReadingMinutes / consumeFocusFilter      |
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
