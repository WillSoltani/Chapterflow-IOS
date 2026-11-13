import CoreKit
import Foundation
import LibraryFeature
import Observation
import PaywallFeature
import SocialFeature
import SwiftUI

/// One exact external navigation request owned by the application shell.
///
/// Every engagement link and push names a mounted screen (CL-057, invariant
/// 24): the Profile tab plus, when the link names one, the Profile route.
enum AppNavigationRequest: Sendable, Equatable {
    case home
    /// The Profile tab, and the route pushed on it (`nil`: Profile's root).
    case profile(ProfileRoute?)
    case book(id: String)
    case chapter(bookId: String, chapter: Int)
    case library(scope: LibraryRequestScope)
    case review
    case pairAccept(code: String)
    case notifications
    case paywall

    var requiresActiveScope: Bool {
        switch self {
        case .book, .home:
            return false
        case .library(let scope):
            return scope == .personal
        case .chapter, .review, .pairAccept, .notifications, .paywall, .profile:
            return true
        }
    }
}

/// Whose library index a request names — the one thing that differs between
/// `chapterflow://library` and Siri's "open **my** library".
///
/// The destination is identical; the authority is not. Encoding it on the
/// request rather than on the caller keeps the auth decision a property of what
/// was asked for, so `requiresActiveScope` stays the single place that decides
/// whether a route waits for sign-in.
enum LibraryRequestScope: Sendable, Equatable {
    /// The browsable catalogue. A public destination a guest may open, which is
    /// what an untargeted `library` link and the "continue" quick action mean.
    case browse
    /// The reader's own library. Private authority: a signed-out device is sent
    /// to sign-in with the route preserved instead of being handed the public
    /// catalogue in place of the shelf the phrase named.
    case personal
}

/// The single mutually-exclusive modal presented over the authenticated shell.
///
/// CF-045 (elevated to spec by AMEND-ARCH-02 §2) requires the router to own a
/// modal enum rather than a scattered set of independent presentation booleans.
enum AppModalRoute: Equatable {
    case paywall(PaywallContext)
    case subscriptionManagement
    case notificationInbox
    /// The blocked-people list, presented from Settings. It is the one screen
    /// where a block can be lifted, so it must be presentable from a surface the
    /// blocked person is filtered out of.
    case blockedPeople
}

/// The single authoritative owner of all app-shell navigation.
///
/// WP-ARCH-02 / CF-045: this narrow `@Observable` scope owns the per-tab
/// `NavigationPath`s (via `Router`), the selected tab, the modal enum, and the
/// one pending prerequisite route that replays after auth. It stores **no**
/// session-graph state — the composition root passes the session facts it needs
/// as parameters — so no single type both stores session state and performs
/// navigation.
///
/// Splitting navigation into its own observable narrows invalidation fan-out:
/// a view that reads only `selectedTab` or a tab `Router` no longer re-renders
/// when unrelated session-lifecycle state (display name, sync status, API
/// health) mutates on the composition root.
@Observable
@MainActor
final class AppRouter {

    // MARK: - Tab selection

    var selectedTab: AppTab = .home

    // MARK: - Per-tab navigation stacks

    let homeRouter     = Router()
    let libraryRouter  = Router()
    let reviewsRouter  = Router()
    let profileRouter  = Router()
    let settingsRouter = Router()

    // MARK: - Pending prerequisite route (auth-gated replay)

    /// One exact external request, plus the account it is bound to, waiting for
    /// private-scope authority. First request wins until consumption or explicit
    /// cancellation.
    private struct PendingNavigation: Equatable {
        var request: AppNavigationRequest
        var accountID: String?
    }

    private var pendingNavigation: PendingNavigation?

    /// The one exact external request waiting for private-scope authority.
    /// Read-only to collaborators so payload and account affinity stay owned here.
    var pendingNavigationRequest: AppNavigationRequest? { pendingNavigation?.request }

    // MARK: - Deep-link presentation payloads

    /// Set when a Handoff or chapter deep link should open the reader immediately.
    var pendingHandoffFlow: ReadingFlow?

    /// Set when a `chapterflow://pair/accept/{code}` Universal Link lands.
    var pendingPairAcceptCode: String = ""

    // MARK: - Guest auth gate

    /// `true` when the user has chosen to browse without signing in.
    var isGuestMode: Bool = false

    /// Whether the auth gate sheet is currently presented.
    var showAuthGate: Bool = false

    /// The action a guest was trying to perform when they hit an auth gate.
    var pendingAuthIntent: AuthGateIntent = .none

    // MARK: - Modal presentation

    /// The single mutually-exclusive modal presented over the shell.
    var presentedModal: AppModalRoute?

    // MARK: - Modal convenience accessors
    //
    // These preserve the historical boolean/context API for `AppRootView` sheet
    // bindings and existing tests while the underlying storage is a single enum.

    var showPaywall: Bool {
        get { if case .paywall = presentedModal { return true } else { return false } }
        set {
            if newValue {
                if case .paywall = presentedModal { return }
                presentedModal = .paywall(.settings)
            } else if case .paywall = presentedModal {
                presentedModal = nil
            }
        }
    }

    var paywallContext: PaywallContext {
        get {
            if case .paywall(let context) = presentedModal { return context }
            return .settings
        }
        set { presentedModal = .paywall(newValue) }
    }

    var showSubscriptionManagement: Bool {
        get { presentedModal == .subscriptionManagement }
        set {
            if newValue {
                presentedModal = .subscriptionManagement
            } else if presentedModal == .subscriptionManagement {
                presentedModal = nil
            }
        }
    }

    var showNotificationInbox: Bool {
        get { presentedModal == .notificationInbox }
        set {
            if newValue {
                presentedModal = .notificationInbox
            } else if presentedModal == .notificationInbox {
                presentedModal = nil
            }
        }
    }

    var showBlockedPeople: Bool {
        get { presentedModal == .blockedPeople }
        set {
            if newValue {
                presentedModal = .blockedPeople
            } else if presentedModal == .blockedPeople {
                presentedModal = nil
            }
        }
    }

    /// Presents the paywall with an exact context in one atomic mutation.
    func presentPaywall(context: PaywallContext) {
        presentedModal = .paywall(context)
    }

    // MARK: - Global search

    /// Opens global search — the destination ⌘F is named for.
    ///
    /// It routes rather than merely selecting a tab: `⌘F` is the system's Find
    /// shortcut, so the user who pressed it has to land somewhere they can type
    /// a query, not on the Library index they were already looking at.
    ///
    /// Idempotent by construction. The Library stack is taken back to its root
    /// before search is pushed, so pressing ⌘F twice — or pressing it from
    /// inside a book — leaves exactly one search screen on the stack instead of
    /// a pile of them the user has to unwind. This mirrors
    /// ``consumeNavigationRequest(_:)``'s book route, which pops for the same
    /// reason.
    func showGlobalSearch() {
        selectedTab = .library
        libraryRouter.popToRoot()
        libraryRouter.push(LibraryRoute.globalSearch)
    }

    // MARK: - Guest mode

    func enterGuestMode() {
        isGuestMode = true
    }

    // MARK: - Auth gate

    func requestAuth(intent: AuthGateIntent) {
        // One actionable request owns the auth transition. A later tap may keep
        // the sheet visible, but cannot overwrite an exact external route.
        guard pendingNavigation == nil else {
            showAuthGate = true
            return
        }
        guard pendingAuthIntent.isNone || pendingAuthIntent == intent else {
            showAuthGate = true
            return
        }
        pendingAuthIntent = intent
        showAuthGate = true
    }

    /// Explicit user cancellation is the only pre-consumption path that drops
    /// an exact pending route.
    func cancelPendingAuthNavigation() {
        pendingNavigation = nil
        pendingAuthIntent = .none
        showAuthGate = false
    }

    // MARK: - Deep-link entry

    func handle(
        deepLink: DeepLink,
        hasActiveScope: Bool,
        currentAccountID: String?,
        authIsSignedOutOrUnknown: Bool
    ) {
        // `nil` names nothing this shell can open — an unknown route, or a
        // known one carrying a value `RouteValue` refuses — and navigates nowhere.
        guard let request = Self.navigationRequest(from: deepLink) else { return }
        route(
            request,
            hasActiveScope: hasActiveScope,
            currentAccountID: currentAccountID,
            authIsSignedOutOrUnknown: authIsSignedOutOrUnknown
        )
    }

    // MARK: - App Intent entry

    /// Routes one App Intent destination through the same typed machinery every
    /// other external entry point uses.
    ///
    /// The mapping is **total**: ``IntentRoute`` has no case that fails to
    /// produce an `AppNavigationRequest`, so an intent cannot resolve to a dead
    /// end, and it has no way to construct a request this router does not own.
    /// Gating, pending-route preservation and exactly-once replay are therefore
    /// identical to a deep link — an intent gets no private-data shortcut and no
    /// bespoke navigation of its own.
    func handle(
        intentRoute: IntentRoute,
        hasActiveScope: Bool,
        currentAccountID: String?,
        authIsSignedOutOrUnknown: Bool
    ) {
        route(
            Self.navigationRequest(from: intentRoute),
            hasActiveScope: hasActiveScope,
            currentAccountID: currentAccountID,
            authIsSignedOutOrUnknown: authIsSignedOutOrUnknown
        )
    }

    /// The one typed destination each intent route names.
    static func navigationRequest(from intentRoute: IntentRoute) -> AppNavigationRequest {
        switch intentRoute {
        case .personalLibrary: .library(scope: .personal)
        case .reviews:         .review
        }
    }

    /// The single body every external request passes through, whatever named it.
    /// Its value check is its own: it refuses a bad value whatever produced the
    /// request (`DeepLinkRouteValueTests` drives it directly).
    func route(
        _ request: AppNavigationRequest,
        hasActiveScope: Bool,
        currentAccountID: String?,
        authIsSignedOutOrUnknown: Bool
    ) {
        // A value that fails validation changes nothing: no tab, no push, no pending route.
        guard Self.carriesValidRouteValues(request) else { return }
        guard request.requiresActiveScope else {
            if !hasActiveScope { isGuestMode = true }
            consumeNavigationRequest(request)
            return
        }
        enqueuePrivateNavigationRequest(
            request,
            hasActiveScope: hasActiveScope,
            currentAccountID: currentAccountID,
            authIsSignedOutOrUnknown: authIsSignedOutOrUnknown
        )
    }

    // MARK: - Handoff presentation (queue-and-replay-once)

    /// Returns the queued Handoff `ReadingFlow` to present now, or `nil` to keep
    /// it queued.
    ///
    /// A Handoff / web-continuation activity can arrive before the private
    /// session scope is active (cold launch, or while signed out). Such a flow
    /// lands in ``pendingHandoffFlow`` and its typed identity (book + chapter +
    /// variant) MUST replay exactly once when scope becomes active — it must not
    /// be dropped. Explicit teardown (``clearNavigationState``) is the only path
    /// that discards a queued Handoff (sign-out / account switch).
    func takePresentableHandoffFlow(hasActiveScope: Bool) -> ReadingFlow? {
        // Scope guard runs BEFORE the clear: while scope is inactive the flow
        // stays queued in `pendingHandoffFlow` (its typed identity is preserved
        // for replay). It is cleared only when it is actually handed back for
        // presentation, guaranteeing exactly-once replay.
        guard hasActiveScope, let flow = pendingHandoffFlow else { return nil }
        pendingHandoffFlow = nil
        return flow
    }

    // MARK: - Pending route lifecycle

    func bindPendingNavigationRequest(to accountID: String) {
        guard var pending = pendingNavigation else { return }
        guard let boundAccountID = pending.accountID else {
            pending.accountID = accountID
            pendingNavigation = pending
            return
        }
        guard boundAccountID == accountID else {
            cancelPendingAuthNavigation()
            return
        }
    }

    private func enqueuePrivateNavigationRequest(
        _ request: AppNavigationRequest,
        hasActiveScope: Bool,
        currentAccountID: String?,
        authIsSignedOutOrUnknown: Bool
    ) {
        // Only `route(_:…)` calls this, and only for a request that needs
        // private scope; the public arm never reaches here.
        if hasActiveScope {
            consumeNavigationRequest(request)
            return
        }

        // First request wins until consumption or explicit cancellation.
        if let pending = pendingNavigation {
            if pending.request == request { showAuthGate = true }
            return
        }
        guard pendingAuthIntent.isNone else { return }

        pendingNavigation = PendingNavigation(request: request, accountID: currentAccountID)
        if authIsSignedOutOrUnknown { isGuestMode = true }
        showAuthGate = true
    }

    /// Replays one exact external route after the matching account scope is
    /// active. The request remains pending if authority is not yet available.
    func replayPendingNavigationRequest(hasActiveScope: Bool, activeAccountID: String?) {
        guard let pending = pendingNavigation,
              pending.request.requiresActiveScope,
              hasActiveScope,
              let activeAccountID else {
            return
        }
        if let boundAccountID = pending.accountID, boundAccountID != activeAccountID {
            cancelPendingAuthNavigation()
            return
        }

        consumeNavigationRequest(pending.request)
        pendingNavigation = nil
        showAuthGate = false
        isGuestMode = false
    }

    private func consumeNavigationRequest(_ request: AppNavigationRequest) {
        switch request {
        case .home:
            selectedTab = .home
            homeRouter.popToRoot()
        case .profile(let route):
            // Pops first, so the link's screen is the one on top — not pushed
            // over whatever the last session left on the Profile stack.
            selectedTab = .profile
            profileRouter.popToRoot()
            if let route { profileRouter.push(route) }
        case .book(let id):
            selectedTab = .library
            libraryRouter.popToRoot()
            libraryRouter.push(LibraryRoute.bookDetail(bookId: id))
        case .chapter(let bookId, let chapter):
            selectedTab = .library
            let flow = ReadingFlow(
                bookId: bookId,
                chapterNumber: chapter,
                variantFamily: .emh
            )
            if pendingHandoffFlow != flow { pendingHandoffFlow = flow }
        case .library:
            // Pops first, for the same reason `showGlobalSearch` does: "open my
            // library" said from the lock screen must land on the library, not
            // on whatever book detail the last session left on that stack.
            selectedTab = .library
            libraryRouter.popToRoot()
        case .review:
            selectedTab = .reviews
        case .pairAccept(let code):
            pendingPairAcceptCode = code
            selectedTab = .profile
        case .notifications:
            selectedTab = .home
            presentedModal = .notificationInbox
        case .paywall:
            presentedModal = .paywall(.settings)
        }
    }

    /// The request a deep link names; `nil` for an unknown link or a value
    /// ``RouteValue`` refuses, so a refused value never becomes a request.
    static func navigationRequest(from deepLink: DeepLink) -> AppNavigationRequest? {
        switch deepLink {
        case .book(let id) where RouteValue.isValid(id, as: .bookId):
            .book(id: id)
        case .chapter(let bookId, let chapter)
            where RouteValue.isValid(bookId, as: .bookId) && RouteValue.isValidChapter(chapter):
            .chapter(bookId: bookId, chapter: chapter)
        case .library:
            .library(scope: .browse)
        case .review:
            .review
        case .pairAccept(let code) where RouteValue.isValid(code, as: .pairCode):
            .pairAccept(code: code)
        case .notifications:
            .notifications
        case .paywall:
            .paywall
        default:
            Self.engagementRequest(from: deepLink)
        }
    }

    /// The server's engagement route vocabulary (CL-057, invariant 24): each
    /// names a mounted screen, never a bare switch to Home.
    private static func engagementRequest(from deepLink: DeepLink) -> AppNavigationRequest? {
        switch deepLink {
        case .home:
            .home
        case .progress, .profile, .engagement:
            .profile(nil)
        case .streak:
            .profile(.streak)
        case .tier:
            .profile(.tier)
        case .achievements:
            .profile(.badges)
        case .journey(let id) where RouteValue.isValid(id, as: .journeyId):
            .profile(.journey(id: id))
        // V2-08: an event link opens the event it names while that event is the
        // running one, else says it is not running; the hub keeps its screen.
        case .event(let id) where RouteValue.isValid(id, as: .eventId):
            .profile(.event(id: id))
        case .events:
            .profile(.seasonalEvent)
        // V2-08: a commitment link opens that commitment's check-in, or says it
        // was not found; the list keeps its screen.
        case .commitment(let id) where RouteValue.isValid(id, as: .commitmentId):
            .profile(.commitment(id: id))
        case .commitments:
            .profile(.commitments)
        case .partner:
            .profile(.partners)
        // Scenarios are listed per chapter only, so no screen can locate one
        // from a link: the inbox is the server's documented fallback.
        case .scenarios, .scenario:
            .notifications
        default:
            nil
        }
    }

    /// CL-061: whether every value `request` carries passes ``RouteValue``.
    /// `route(_:)` checks it for every entry point, whatever produced the request.
    static func carriesValidRouteValues(_ request: AppNavigationRequest) -> Bool {
        switch request {
        case .book(let id):
            return RouteValue.isValid(id, as: .bookId)
        case .chapter(let bookId, let chapter):
            return RouteValue.isValid(bookId, as: .bookId) && RouteValue.isValidChapter(chapter)
        case .pairAccept(let code):
            return RouteValue.isValid(code, as: .pairCode)
        case .profile(.journey(let id)?):
            return RouteValue.isValid(id, as: .journeyId)
        case .profile(.event(let id)?):
            return RouteValue.isValid(id, as: .eventId)
        case .profile(.commitment(let id)?):
            return RouteValue.isValid(id, as: .commitmentId)
        case .home, .profile, .library, .review, .notifications, .paywall:
            return true
        }
    }

    // MARK: - Teardown

    /// Clears the navigation surface on sign-out / account switch. The composition
    /// root owns non-navigation presentation resets (banners, intent stores,
    /// widget reloads) separately.
    func clearNavigationState(preservingPendingNavigation: Bool = false) {
        pendingHandoffFlow = nil
        if !preservingPendingNavigation {
            pendingNavigation = nil
        }
        pendingPairAcceptCode = ""
        presentedModal = nil
        pendingAuthIntent = .none
        showAuthGate = false
        homeRouter.popToRoot()
        libraryRouter.popToRoot()
        reviewsRouter.popToRoot()
        profileRouter.popToRoot()
        settingsRouter.popToRoot()
        selectedTab = .home
    }
}
