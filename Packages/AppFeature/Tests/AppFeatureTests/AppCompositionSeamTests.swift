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

    /// WP-ARCH-02b red proof. Against the pre-carve baseline `AppModel` stored
    /// ~38 class-scope properties (auth, navigation, ~16 feature repos/services,
    /// and the ~12-property session-transition state machine). After the split
    /// the composition root keeps only its environment/router/session-coordinator
    /// references plus a handful of presentation flags.
    @Test("AppModel stays within the 15 stored-property ceiling")
    func appModelStaysWithinStoredPropertyCeiling() {
        // Exclude Observation macro plumbing (labels containing "$"); count the
        // logical stored properties, tolerating the macro's `_`-prefixed backing.
        let storedCount = Mirror(reflecting: makeTestAppModel()).children
            .filter { !($0.label ?? "").contains("$") }
            .count
        #expect(storedCount <= 15)
    }

    @Test("AppRouter stays within the 15 stored-property ceiling")
    func appRouterStaysWithinStoredPropertyCeiling() {
        // Exclude Observation macro plumbing (labels containing "$"); count the
        // logical stored properties, tolerating the macro's `_`-prefixed backing.
        let storedCount = Mirror(reflecting: AppRouter()).children
            .filter { !($0.label ?? "").contains("$") }
            .count
        #expect(storedCount <= 15)
    }

    // MARK: - WP-ARCH-02b: AppEnvironment is an immutable process container

    @Test("AppEnvironment is a non-observable immutable process container")
    func appEnvironmentUsesImmutableLetStorage() {
        let env = makeTestAppModel().environment
        let mirror = Mirror(reflecting: env)
        // Not `@Observable`: the Observation macro adds `$`-labelled plumbing
        // (`_$observationRegistrar`, `_`-backed tracked vars). An immutable
        // let-only container has none. This is the runtime-observable proxy for
        // "let storage only" — Mirror cannot read declared mutability directly.
        let macroChildren = mirror.children.filter { ($0.label ?? "").contains("$") }
        #expect(macroChildren.isEmpty)
        // Aggregation is its job, but it stays within its own 15-property ceiling.
        let storedCount = mirror.children
            .filter { !($0.label ?? "").contains("$") }
            .count
        #expect(storedCount > 0)
        #expect(storedCount <= 15)
        #expect(mirror.displayStyle == .class)
    }

    // MARK: - WP-ARCH-02b: composition root imports ≤ 3 feature packages

    @Test("AppModel imports at most three feature packages")
    func appModelImportsAtMostThreeFeaturePackages() throws {
        let source = try appModelSource()
        let featurePackages: Set<String> = [
            "LibraryFeature", "ReaderFeature", "QuizFeature", "PaywallFeature",
            "EngagementFeature", "AIFeature", "SocialFeature",
            "NotificationsFeature", "OnboardingFeature", "SettingsFeature",
        ]
        let importedModules = Set(
            source.split(separator: "\n").compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("import ") else { return nil }
                return String(trimmed.dropFirst("import ".count))
                    .trimmingCharacters(in: .whitespaces)
            }
        )
        let featureImports = importedModules.intersection(featurePackages)
        #expect(
            featureImports.count <= 3,
            "AppModel imports feature packages: \(featureImports.sorted())"
        )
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

/// Reads `AppModel.swift` from the package `Sources` tree relative to this test
/// file so the import-bound assertion is deterministic and fixture-free.
private func appModelSource(file: StaticString = #filePath) throws -> String {
    let sourceURL = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent() // AppFeatureTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // AppFeature (package root)
        .appendingPathComponent("Sources/AppFeature/AppModel.swift")
    return try String(contentsOf: sourceURL, encoding: .utf8)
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
