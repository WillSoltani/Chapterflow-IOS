import SwiftUI
import StoreKit
import CoreKit
import CoreSpotlight
import DesignSystem
import Models
import Networking
import Persistence
import AuthKit
import LibraryFeature
import ReaderFeature
import QuizFeature
import PaywallFeature
import EngagementFeature
import AIFeature
import SocialFeature
import NotificationsFeature
import OnboardingFeature
import SettingsFeature
import SyncEngine

extension AppRootView {
    @ViewBuilder
    var authGateSheetContent: some View {
        #if os(iOS)
        AuthGateSheet(
            authService: model.authService,
            sessionManager: model.session,
            intent: model.pendingAuthIntent
        )
        #if DEBUG
        .safeAreaInset(edge: .bottom) {
            if model.canCompleteDeferredHermeticAuth {
                Button("Complete hermetic sign-in") {
                    model.completeDeferredHermeticSignIn()
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("hermetic-auth-complete")
                .padding(.cfSpacing16)
            }
        }
        #endif
        .presentationDetents([.large])
        #else
        EmptyView()
        #endif
    }

    // MARK: - Profile tab

    /// The Profile tab, plus the engagement screens it can push.
    ///
    /// `SocialFeature` does not depend on `EngagementFeature` and must not
    /// start to (`scripts/ci/package-graph.json`). This shell depends on both,
    /// so it is the one place the destinations can be built — and it builds
    /// them from the SESSION-OWNED models, never from models made here: a model
    /// constructed in a view body is a second owner of account state, and the
    /// streak model is also what the lock-screen countdown observes.
    ///
    /// With no active matching scope there are no such models, so no routes are
    /// offered and no affordance is drawn. That is the honest state, not an
    /// empty screen behind a chevron.
    @ViewBuilder
    var profileTab: some View {
        // The served `social` switch (OD-19): while it is false the accept sheet
        // never sees a pair-accept code, and the link lands on an alert instead.
        let flags = RemoteKillSwitches.current
        ProfileView(
            repository: model.sessionCoordinator.socialRepository,
            pendingPairAcceptCode: Binding(
                get: { RemoteKillSwitches.pairAcceptCode(pending: model.pendingPairAcceptCode, flags: flags) },
                set: { model.pendingPairAcceptCode = $0 }
            ),
            engagement: profileEngagementDestinations
        )
        // Whether an event is running decides whether Profile lists it.
        .task(id: model.activeScopeInstanceID) {
            model.activeSessionFeatureModels?.engagementSurfaces?.loadProfileFacts()
        }
        .alert(
            "Not available right now",
            isPresented: Binding(
                get: { RemoteKillSwitches.pairLinkIsUnavailable(pending: model.pendingPairAcceptCode, flags: flags) },
                set: { if !$0 { model.pendingPairAcceptCode = "" } }
            )
        ) {
            Button("OK") { model.pendingPairAcceptCode = "" }
        } message: {
            Text("Reading partners are turned off for the moment. Try the invite link again later.")
        }
    }

    var profileEngagementDestinations: ProfileEngagementDestinations? {
        guard let models = model.activeSessionFeatureModels else { return nil }
        let surfaces = models.engagementSurfaces
        let profileRouter = model.profileRouter
        let openBook: (String) -> Void = { [model] bookId in model.handle(deepLink: .book(id: bookId)) }
        let flags = RemoteKillSwitches.current
        return ProfileEngagementDestinations(
            // The served `shop` switch (OD-19) withdraws the shop's one route.
            routes: RemoteKillSwitches.profileRoutes([.streak, .dailyGoal] + (surfaces?.profileRoutes ?? []), flags: flags),
            linkRoutes: surfaces == nil ? [] : SessionEngagementSurfaces.profileLinkRoutes,
            router: profileRouter,
            build: { route in
                Self.profileDestination(
                    route,
                    models: models,
                    // Read when a route is built, never while listing routes.
                    socialRepository: { [model] in model.sessionCoordinator.socialRepository },
                    openBook: openBook,
                    returnToProfile: { profileRouter.popToRoot() },
                    flags: flags
                ) ?? AnyView(EmptyView())
            }
        )
    }

    /// The screen behind each Profile route, from the session's own models;
    /// `nil` for a route this owner has no model for (it is then not offered).
    static func profileDestination(
        _ route: ProfileRoute,
        models: SessionFeatureModels,
        socialRepository: () -> any SocialRepository,
        openBook: @escaping (String) -> Void,
        returnToProfile: @escaping @MainActor () -> Void,
        flags: FeatureFlags = RemoteKillSwitches.current
    ) -> AnyView? {
        switch route {
        case .streak:
            return AnyView(StreakView(model: models.streak))
        case .dailyGoal:
            return AnyView(DailyGoalView(model: models.dailyGoal))
        case .partners:
            // Offered only as a link route, i.e. only with the scope's surfaces.
            guard models.engagementSurfaces != nil else { return nil }
            // A `partner` link while the `social` switch is false (OD-19).
            guard RemoteKillSwitches.opensPartners(flags: flags) else {
                return AnyView(RemoteSurfaceUnavailableView())
            }
            return AnyView(PairsView(repository: socialRepository()))
        default:
            break
        }
        // Every other route is offered only with the scope's surfaces.
        guard let surfaces = models.engagementSurfaces else { return nil }
        switch route {
        case .badges:
            return AnyView(BadgesView(model: surfaces.badges))
        case .tier:
            return AnyView(TierView(model: surfaces.tier))
        case .insightPoints:
            return AnyView(FlowPointsView(model: surfaces.flowPoints))
        case .journeys:
            return AnyView(JourneysListView(model: surfaces.journeys, onOpenBook: openBook))
        case .journey(let id):
            return AnyView(JourneyLinkView(model: surfaces.journeys, journeyId: id, onOpenBook: openBook))
        case .seasonalEvent:
            return AnyView(SeasonalEventLinkView(model: surfaces.seasonalEvent, onNoneActive: returnToProfile))
        case .commitments:
            return AnyView(CommitmentsView(model: surfaces.commitments))
        case .streak, .dailyGoal, .partners:
            return nil  // built above
        }
    }

    // MARK: - Home Today lane (CL-108, invariant 23)

    /// The Today lane's inputs: the SAME engagement repository, goal and streak
    /// models the scope owns, and a tap that starts the review session. `nil`
    /// without an active scope's surfaces — guests get no Today lane.
    var homeTodayInputs: HomeTodayInputs? {
        guard let models = model.activeSessionFeatureModels,
              let surfaces = models.engagementSurfaces else { return nil }
        let reviews = models.reviews
        return HomeTodayInputs(
            engagementRepository: surfaces.engagementRepository,
            dailyGoal: models.dailyGoal,
            streak: models.streak,
            onStartReview: { [model] in
                model.selectedTab = .reviews
                reviews.startSession()
            }
        )
    }

    // MARK: - Chapter-end Apply sheet (invariant 21)

    /// The chapter sheet's models and Report producer, only with an active
    /// scope's surfaces. Without it the reader draws no Reflect CTA.
    var chapterApplyEntry: ChapterApplyEntry? {
        guard let surfaces = model.activeSessionFeatureModels?.engagementSurfaces else { return nil }
        return ChapterApplyEntry(
            hub: surfaces.chapterApply,
            reporter: CommunityScenarioReporter(repository: model.sessionCoordinator.socialRepository)
        )
    }

    // MARK: - Guest tab view

    /// Tab shell for unauthenticated guests — same layout as `mainTabView` but
    /// with the auth gate sheet and affordance pill layered on top.
    var guestTabView: some View {
        guestTabShell
            #if os(iOS)
            .sheet(isPresented: Binding(
                get: { model.showAuthGate },
                set: { isPresented in
                    if isPresented {
                        model.showAuthGate = true
                    } else {
                        if model.session.authState == .signedOut {
                            model.cancelPendingAuthNavigation()
                        } else {
                            model.showAuthGate = false
                        }
                    }
                }
            )) {
                authGateSheetContent
            }
            #endif
    }

    var guestTabShell: some View {
        TabView(selection: $model.selectedTab) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                guestTabContent(for: .home)
            }
            Tab("Library", systemImage: "books.vertical", value: AppTab.library) {
                guestTabContent(for: .library)
            }
            Tab("Reviews", systemImage: "star", value: AppTab.reviews) {
                guestTabContent(for: .reviews)
            }
            Tab("Profile", systemImage: "person.crop.circle", value: AppTab.profile) {
                guestTabContent(for: .profile)
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                guestTabContent(for: .settings)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tint(.cfAccent)
        // Guests get the same keyboard as everyone else, and — like everyone
        // else — no ⌘ shortcuts: `IPadKeyboardShortcutsView` is unmounted in
        // both shells, for the reason recorded at the other mount site in
        // `AppRootView` and on the type itself.
        .safeAreaInset(edge: .bottom) {
            GuestAffordancePill {
                model.requestAuth(intent: .none)
            }
        }
        .overlay(alignment: .top) {
            OfflineBannerView(isOffline: !model.reachability.isConnected)
                .padding(.top, .cfSpacing8)
                .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.reachability.isConnected)
        }
    }

    // MARK: - Guest tab content

    @ViewBuilder
    func guestTabContent(for tab: AppTab) -> some View {
        let authGateClosure: (String, VariantFamily) -> Void = { bookId, variantFamily in
            model.requestAuth(intent: .startBook(bookId: bookId, variantFamily: variantFamily))
        }
        let requireAuthClosure: () -> Void = {
            model.requestAuth(intent: .none)
        }

        switch tab {
        case .home:
            HomeView(
                repository: model.sessionCoordinator.libraryRepository,
                bookDetailRepository: model.sessionCoordinator.bookDetailRepository,
                aiRepository: nil,
                preferences: model.guestPreferences,
                store: model.guestKeyValueStore,
                isGuest: true,
                workPermit: model.guestWorkPermit,
                onOpenReader: nil, // guests can't open the reader
                onShowPaywall: nil,
                onRequireAuth: requireAuthClosure,
                onSignInRequired: authGateClosure
            )
        case .library:
            LibraryView(
                repository: model.sessionCoordinator.libraryRepository,
                bookDetailRepository: model.sessionCoordinator.bookDetailRepository,
                router: model.libraryRouter,
                aiRepository: nil,
                preferences: model.guestPreferences,
                store: model.guestKeyValueStore,
                isGuest: true,
                workPermit: model.guestWorkPermit,
                onOpenReader: nil,
                onShowPaywall: nil,
                onRequireAuth: requireAuthClosure,
                onSignInRequired: authGateClosure
            )
        case .reviews:
            NavigationStack {
                GuestTabEmptyView(
                    systemImage: "star",
                    title: "Reviews",
                    description: "Create a free account to access spaced-repetition reviews.",
                    onCreateAccount: requireAuthClosure
                )
                .navigationTitle("Reviews")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
            }
        case .profile:
            NavigationStack {
                GuestTabEmptyView(
                    systemImage: "person.crop.circle",
                    title: "Profile",
                    description: "Create a free account to track your progress and connect with others.",
                    onCreateAccount: requireAuthClosure
                )
                .navigationTitle("Profile")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
            }
        case .settings:
            // A reduced Settings, not a sign-up wall (CL-171, OD-18): legal,
            // About, the device's appearance and one create-account row. No
            // account-scoped object is built for it.
            GuestSettingsView(onCreateAccount: requireAuthClosure)
        }
    }
}
