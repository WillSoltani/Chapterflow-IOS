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

    var referralSheetContent: some View {
        NavigationStack {
            ReferralView(
                repository: model.sessionCoordinator.socialRepository,
                pendingReferralCode: model.pendingReferralCode
            )
        }
    }

    // MARK: - Profile tab

    /// The Profile tab, plus the two engagement screens it can push.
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
        ProfileView(
            repository: model.sessionCoordinator.socialRepository,
            pendingPairAcceptCode: $model.pendingPairAcceptCode,
            pendingReferralCode: $model.pendingReferralCode,
            engagement: profileEngagementDestinations
        )
    }

    var profileEngagementDestinations: ProfileEngagementDestinations? {
        guard let models = model.activeSessionFeatureModels else { return nil }
        return ProfileEngagementDestinations(
            routes: [.streak, .dailyGoal],
            build: { route in
                switch route {
                case .streak:
                    AnyView(StreakView(model: models.streak))
                case .dailyGoal:
                    AnyView(DailyGoalView(model: models.dailyGoal))
                }
            }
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
            NavigationStack {
                GuestTabEmptyView(
                    systemImage: "gearshape",
                    title: "Settings",
                    description: "Create a free account to access settings.",
                    onCreateAccount: requireAuthClosure
                )
                .navigationTitle("Settings")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
            }
        }
    }
}
