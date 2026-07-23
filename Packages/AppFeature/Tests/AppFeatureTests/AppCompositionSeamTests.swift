import AuthKit
import CoreKit
import Foundation
import Testing
@testable import AppFeature

/// WP-ARCH-02 structural acceptance (AMEND-ARCH-02 §1). These prove the
/// composition-root split: navigation ownership lives in a dedicated `AppRouter`
/// scope, so no single type both stores session state and performs navigation.
///
/// Red proof: `appModelDoesNotStoreRoutersDirectly` fails against the pre-split
/// baseline (AppModel owned the five per-tab `Router`s directly) and passes once
/// navigation moves to `AppRouter`.
@Suite("WP-ARCH-02 composition seam")
@MainActor
struct AppCompositionSeamTests {

    // MARK: - AC (c): no single type stores session state AND performs navigation

    @Test("AppModel no longer directly stores per-tab navigation routers")
    func appModelDoesNotStoreRoutersDirectly() {
        let model = makeTestAppModel()
        let directRouterChildren = Mirror(reflecting: model).children
            .filter { $0.value is Router }
        #expect(directRouterChildren.isEmpty)
    }

    @Test("AppModel owns exactly one AppRouter navigation scope")
    func appModelHoldsRouterScope() {
        let model = makeTestAppModel()
        let routerChildren = Mirror(reflecting: model).children
            .filter { $0.value is AppRouter }
        #expect(routerChildren.count == 1)
    }

    @Test("AppRouter performs navigation but stores no session-graph state")
    func appRouterStoresNoSessionState() {
        let router = AppRouter()
        let sessionShapedChildren = Mirror(reflecting: router).children.filter { child in
            let typeName = String(describing: type(of: child.value))
            return typeName.contains("Session")
        }
        #expect(sessionShapedChildren.isEmpty)
        // It does own the per-tab navigation stacks.
        let routerChildren = Mirror(reflecting: router).children.filter { $0.value is Router }
        #expect(routerChildren.count == 5)
    }

    @Test("SessionScope stores session state but performs no navigation")
    func sessionScopeStoresNoNavigation() {
        let context = makeSeamAccountContext()
        let scope = SessionScope(context: context)
        let navShapedChildren = Mirror(reflecting: scope).children.filter { child in
            child.value is Router || child.value is AppRouter
        }
        #expect(navShapedChildren.isEmpty)
    }

    // MARK: - AC (a): successor composition type ≤ 15 stored properties

    @Test("AppRouter stays within the 15 stored-property ceiling")
    func appRouterStaysWithinStoredPropertyCeiling() {
        // Exclude Observation macro plumbing (labels containing "$"); count the
        // logical stored properties, tolerating the macro's `_`-prefixed backing.
        let storedCount = Mirror(reflecting: AppRouter()).children
            .filter { !($0.label ?? "").contains("$") }
            .count
        #expect(storedCount <= 15)
    }

    // MARK: - AC (b): navigation factory resolves without the composition root

    @Test("AppRouter resolves and routes deep links without referencing AppModel")
    func appRouterResolvesWithoutCompositionRoot() {
        // Constructed with no AppModel/composition-root reference at all.
        let router = AppRouter()

        // Public book route: guest-visible, no active scope required.
        router.handle(
            deepLink: .book(id: "seam-book"),
            hasActiveScope: false,
            currentAccountID: nil,
            authIsSignedOutOrUnknown: true
        )
        #expect(router.selectedTab == .library)
        #expect(router.libraryRouter.depth == 1)
        #expect(router.isGuestMode)

        // Private route with no scope: enqueued as the pending prerequisite route.
        let privateRouter = AppRouter()
        privateRouter.handle(
            deepLink: .review,
            hasActiveScope: false,
            currentAccountID: nil,
            authIsSignedOutOrUnknown: true
        )
        #expect(privateRouter.pendingNavigationRequest == .review)
        #expect(privateRouter.showAuthGate)

        // Replays exactly once when scope authority arrives.
        privateRouter.replayPendingNavigationRequest(
            hasActiveScope: true,
            activeAccountID: "seam-account"
        )
        #expect(privateRouter.selectedTab == .reviews)
        #expect(privateRouter.pendingNavigationRequest == nil)
    }

    // MARK: - Modal enum shape (CF-045 elevated spec)

    @Test("modal presentation is a single mutually-exclusive enum")
    func modalPresentationIsSingleEnum() {
        let router = AppRouter()
        #expect(router.presentedModal == nil)

        router.presentPaywall(context: .settings)
        #expect(router.showPaywall)
        #expect(!router.showNotificationInbox)

        router.showNotificationInbox = true
        #expect(router.showNotificationInbox)
        #expect(!router.showPaywall)

        router.showNotificationInbox = false
        #expect(router.presentedModal == nil)
    }
}

@MainActor
private func makeSeamAccountContext() -> AccountContext {
    guard let identity = SessionIdentity(
        subject: "seam-account",
        username: "Reader",
        email: nil,
        source: .cognitoUserPool
    ) else {
        preconditionFailure("Seam identity must construct")
    }
    return AccountContext(identity: identity, config: makeTestValidatedConfig())
}
