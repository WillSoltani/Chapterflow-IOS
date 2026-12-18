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

/// The top-level entry point for the app's UI.
///
/// Gates content on `AuthState`:
/// - `.unknown`        → `ProgressView` (Amplify resolving startup state)
/// - `.signedOut`      → `AuthFlowView` (Welcome / sign-in + email flows)
/// - `.signedIn`       → main `TabView` (sidebarAdaptable, Liquid Glass tab bar)
/// - `.reconnecting`   → main `TabView` + non-destructive top banner
/// - `.reauthRequired` → main `TabView` + `ReauthView` sheet (blocking)
public struct AppRootView: View {
    // Internal so same-module extensions split across files can read the
    // injected observable and form bindings through `@Bindable`.
    @Bindable var model: AppModel
    @State private var readingFlow: ReadingFlow?
    @State private var showQueuedToast = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview

    // Observed so SwiftUI tracks changes written by App Intents perform().
    private let intentStore = IntentActionStore.shared

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        gatedContent
            // Force-update / maintenance gate (B4) — one hook covering every screen.
            .appConfigGate(model.appConfigService)
            #if DEBUG
            .shakeToDebug(model: model)
            #endif
            .environment(model.reachability)
            // The book-titled paywall (CL-169): set once, read by every Book Detail.
            .environment(\.bookPaywall, BookPaywallAction { [model] title in
                model.paywallContext = .bookDetail(bookTitle: title)
                model.showPaywall = true
            })
            // The captures banner and the screen it opens (defined in
            // `CapturedItemsView.swift`; this file is at the 600-line ceiling).
            // On the ROOT chain, never inside `mainTabView`: "Waiting for you
            // to sign in" and "Waiting for your account to open" describe a
            // device showing the auth flow, the guest shell or the transition
            // progress view — so mounted in the signed-in shell those two states
            // cannot be seen in the states they describe, and setting the banner
            // flag with nothing on screen to draw it is a flag, not a route.
            // Pinned by `CaptureSurfaceReachabilityTests`.
            .capturesSurface(model: model)
            .task {
                model.startRootServices()
            }
            .onOpenURL { url in model.handle(url: url) }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    model.consumeAudioControlCommand()
                    model.consumePendingReadingMinutes()
                    model.consumeControlIntentAction()
                    // Home-screen quick-action taps (entry #6) and the Reading
                    // Focus filter (entry #7b) replay on every foreground; each
                    // consumer is consume-and-clear / idempotent, so a repeated
                    // .active never double-routes.
                    model.consumeQuickAction()
                    model.consumeFocusFilter()
                    model.consumeHermeticIntentInvocation()
                    model.triggerForegroundSync()
                    // The streak's heartbeat (WP-ENGAGE-02): TTL-rationed, but
                    // the wall clock moved, and that decides whether the streak
                    // is at risk. The App Group snapshot publishes on
                    // `.background` — see `DashboardModel.publishSnapshot(within:)`.
                    model.refreshEngagementForForeground()
                    // Off the transition itself: the drain is bounded and
                    // yielding, but a scene-phase handler is not the place to
                    // start file and JSON work at all (AGENTS §9).
                    Task { await model.importStagedCaptures() }
                    Task { await model.appConfigService.refresh() } // re-check gate on foreground
                case .background:
                    // The widgets' data, refreshed when it starts mattering:
                    // the reader has left and can now see them.
                    model.publishSnapshotForBackground()
                    model.scheduleBackgroundTasks()
                    model.sessionCoordinator.analytics.beacon("app_background")
                    Task { await model.sessionCoordinator.analytics.flush() }
                default:
                    break
                }
            }
            .onChange(of: model.sessionCoordinator.activeAudioPlayerModel?.isPlaying ?? false) { _, isPlaying in
                model.publishAudioPlayingState(isPlaying)
            }
            .onChange(of: intentStore.pendingRoute) { _, route in
                guard let route else { return }
                intentStore.pendingRoute = nil
                model.handle(intentRoute: route)
            }
            .onChange(of: intentStore.pendingAudioPlay) { _, request in
                guard let request else { return }
                intentStore.pendingAudioPlay = nil
                guard let audioPlayerModel = model.sessionCoordinator.activeAudioPlayerModel else { return }
                Task {
                    await audioPlayerModel.play(
                        bookId: request.bookId,
                        chapterNumber: request.chapterNumber
                    )
                }
            }
            .onChange(of: model.sessionScopePhase) { _, phase in
                guard phase == .active, model.hasActiveMatchingSessionScope else {
                    readingFlow = nil
                    return
                }
                model.replayPendingNavigationRequest()
                // A cold launch reaches `.active` before the account's scope
                // does, so that pass had no account to import into and held
                // every row — with the reason it observed then, which was
                // "nobody is signed in". That measurement stops being about
                // this reader the moment an account opens, and leaving it up
                // tells somebody who has just signed IN to sign in. Drop it
                // first, synchronously, so the window is not one main-actor hop
                // wide; the screen falls back to "checking", which is what is
                // true. Then drain again, or a capture made while the app was
                // closed waits for a second foreground.
                model.invalidateCaptureMeasurement()
                Task { await model.importStagedCaptures() }
                presentHandoffIfReady()   // replays a Handoff queued before scope was active
                if !model.pendingAuthIntent.isNone {
                    Task { await model.replayPendingIntent { readingFlow = $0 } }
                }
            }
            .onChange(of: model.activeScopeInstanceID) { oldScopeID, newScopeID in
                // Close a stale reader only on a genuine account switch (one active
                // scope replaced by a different one). The initial activation
                // (nil → first scope) has no stale reader to close, and clearing it
                // here would clobber the exact deep-link / Handoff flow that the
                // `sessionScopePhase` seam presents in this same activation cycle —
                // both signals derive from the one scope-activation mutation.
                guard let oldScopeID, oldScopeID != newScopeID else { return }
                readingFlow = nil
            }
            // Core Spotlight — activity from a Spotlight search result.
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                guard
                    let urlString = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                    let url = URL(string: urlString)
                else { return }
                model.handle(url: url)
            }
            // Universal Links — iOS delivers https://chapterflow.ca/... and
            // https://app.chapterflow.ca/... taps as NSUserActivityTypeBrowsingWeb
            // with the URL in `webpageURL`. onOpenURL only covers custom-scheme
            // URLs, so this handler is needed for Universal Links from Safari, etc.
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                guard let url = activity.webpageURL else { return }
                model.handle(url: url)
            }
            // Continuity Handoff — resume a reading session advertised by another
            // iOS device (or this device's prior session) via userActivity(_:).
            .onContinueUserActivity(HandoffActivityType.reading) { activity in
                guard
                    let info = activity.userInfo,
                    let bookId = info[HandoffKeys.bookId] as? String,
                    let chapter = info[HandoffKeys.chapterNumber] as? Int
                else { return }
                let variantRaw = info[HandoffKeys.variantFamily] as? String
                model.handleHandoff(bookId: bookId, chapterNumber: chapter, variantFamilyRaw: variantRaw)
            }
            // Open the reader directly when a Handoff or intent sets pendingHandoffFlow.
            // Pre-scope Handoffs stay queued; presented exactly once when ready.
            .onChange(of: model.pendingHandoffFlow) { _, _ in presentHandoffIfReady() }
            .onChange(of: model.sessionCoordinator.syncStatus?.pendingCount) { oldCount, newCount in
                guard !model.reachability.isConnected else { return }
                guard let old = oldCount, let new = newCount, new > old else { return }
                showQueuedToast = true
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    showQueuedToast = false
                }
            }
            .alert(
                SignOutFailureContent.heading,
                isPresented: Binding(
                    get: { model.showsSignOutFailure },
                    set: { if !$0 { model.dismissSignOutFailure() } }
                )
            ) {
                Button(SignOutFailureContent.retryAction) {
                    model.dismissSignOutFailure()
                    Task { await model.signOut() }
                }
                Button(SignOutFailureContent.cancelAction, role: .cancel) {
                    model.dismissSignOutFailure()
                }
            } message: {
                Text(SignOutFailureContent.message)
            }
    }

    /// Presents a queued Handoff reader flow iff scope is active, replaying its
    /// exact typed identity at most once; otherwise it stays queued (not dropped).
    private func presentHandoffIfReady() {
        guard let flow = model.takePresentableHandoffFlow() else { return }
        if readingFlow != flow { readingFlow = flow }
    }

    // MARK: - Auth-gated root content

    @ViewBuilder
    private var gatedContent: some View {
        if model.presentsLocalAuthDegradedState {
            LocalAuthDegradedView(reason: model.session.localAuthDegrade) { await model.resetDegradedLocalAuth() }
        } else {
            authGatedContent
                // The ⌘ commands' target: the shell drawn, or nil (CL-173).
                .focusedSceneValue(
                    \.appCommandContext,
                    AppCommandContext.make(model: model, isReaderPresented: readingFlow != nil)
                )
        }
    }

    @ViewBuilder
    private var authGatedContent: some View {
        switch model.session.authState {
        case .unknown:
            if model.isCoordinatingSignOut {
                SessionTransitionProgressView(kind: .signingOut)
            } else {
                SessionLaunchGateView(session: model.session)
            }

        case .signedOut:
            if model.canPresentSignedOutEntry {
                // Guest mode: show the full tab shell with public content available.
                // The auth gate sheet and affordance pill are layered on top.
                if model.isGuestMode {
                    guestTabView
                } else {
                    authFlowContent
                }
            } else {
                SessionTransitionProgressView(kind: .signingOut)
            }

        case .signedIn, .reauthRequired, .reconnecting:
            switch model.sessionScopePhase {
            case .active:
                if model.hasActiveMatchingSessionScope {
                    mainTabView
                        .reauthSurface(model: model)
                        .overlay(alignment: .top) { SessionStatusOverlay(session: model.session) }
                        #if os(iOS)
                        .fullScreenCover(
                            isPresented: Binding(
                                get: { !model.sessionCoordinator.preferences.onboardingCompleted },
                                set: { _ in }
                            )
                        ) {
                            OnboardingFlowView(
                                preferences: model.sessionCoordinator.preferences,
                                repository: model.sessionCoordinator.onboardingRepository,
                                goalStore: model.sessionCoordinator.dailyGoalStore,
                                draftStore: OnboardingDraftStore(
                                    store: model.sessionCoordinator.keyValueStore
                                ),
                                workPermit: model.sessionCoordinator.workPermit,
                                analytics: model.sessionCoordinator.analytics,
                                reminderSink: OnboardingReminderBridge(
                                    settings: model.sessionCoordinator.notificationSettingsModel
                                )
                            )
                        }
                        #endif
                        // Replays an onboarding completion the user finished
                        // offline. Keyed on account + foreground + reachability,
                        // not launch alone: a user who finishes offline and
                        // regains network without relaunching must still get the
                        // owed write sent, because that is what the queued copy
                        // promises. `.task(id:)` cancels the prior attempt, so
                        // the replays cannot overlap.
                        .task(id: onboardingReplayTrigger) {
                            guard onboardingReplayTrigger.shouldAttempt else { return }
                            await OnboardingPendingCompletionSync(
                                repository: model.sessionCoordinator.onboardingRepository,
                                draftStore: OnboardingDraftStore(
                                    store: model.sessionCoordinator.keyValueStore
                                ),
                                preferences: model.sessionCoordinator.preferences,
                                // The completion route stores no reminder time,
                                // so the answer can only ever be scheduled here.
                                reminderSink: OnboardingReminderBridge(
                                    settings: model.sessionCoordinator.notificationSettingsModel
                                )
                            ).flush()
                        }
                } else {
                    SessionTransitionProgressView(kind: .switchingAccounts)
                }
            case .failure:
                SessionScopeRecoveryView(
                    onRetry: { Task { await model.reconcileCurrentSession() } },
                    onSignOut: { Task { await model.signOut() } }
                )
            case .quiescing:
                SessionTransitionProgressView(
                    kind: model.isCoordinatingSignOut ? .signingOut : .switchingAccounts
                )
            case .none, .preparing:
                SessionTransitionProgressView(kind: .preparing)
            }
        }
    }

    /// Identity for the queued-onboarding-completion replay.
    private var onboardingReplayTrigger: OnboardingReplayTrigger {
        OnboardingReplayTrigger(
            accountID: model.sessionCoordinator.activeAccountID,
            isForeground: scenePhase == .active,
            isReachable: model.reachability.isConnected,
            hasLeftOnboarding: model.sessionCoordinator.preferences.onboardingCompleted
        )
    }

    @ViewBuilder
    private var authFlowContent: some View {
        #if os(iOS)
        AuthFlowView(
            authService: model.authService,
            sessionManager: model.session,
            onBrowseAsGuest: { model.enterGuestMode() }
        )
        #else
        EmptyView()
        #endif
    }

    // MARK: - Main tab view (`guestTabView` / `guestTabShell`: AppRootView+TabContent.swift, WP-NAV-02)

    /// Five-tab shell using the iOS 18 `Tab { }` API with `.sidebarAdaptable`
    /// so iPad gets a collapsible sidebar and iPhone/Mac get a native tab bar
    /// (which receives the Liquid Glass treatment automatically on iOS/macOS 26+).
    private var mainTabView: some View {
        TabView(selection: $model.selectedTab) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                tabContent(for: .home)
            }
            .badge(model.sessionCoordinator.notificationInboxModel.unreadCount)
            Tab("Library", systemImage: "books.vertical", value: AppTab.library) {
                tabContent(for: .library)
            }
            Tab("Reviews", systemImage: "star", value: AppTab.reviews) {
                tabContent(for: .reviews)
            }
            Tab("Profile", systemImage: "person.crop.circle", value: AppTab.profile) {
                tabContent(for: .profile)
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                tabContent(for: .settings)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tint(.cfAccent)
        .environment(model.sessionCoordinator.audioPlayerModel)
        .safeAreaInset(edge: .bottom) {
            MiniPlayerBar()
                .environment(model.sessionCoordinator.audioPlayerModel)
        }
        #if os(iOS)
        .fullScreenCover(
            item: Binding(
                get: {
                    SessionPrivatePresentationGate.item(
                        readingFlow,
                        hasActiveMatchingScope: model.hasActiveMatchingSessionScope
                    )
                },
                set: { readingFlow = $0 }
            )
        ) { flow in
            ReadingFlowView(
                flow: flow,
                readerRepository: model.sessionCoordinator.readerRepository,
                quizRepository: model.sessionCoordinator.quizRepository,
                annotationRepository: model.sessionCoordinator.annotationRepository,
                preferences: model.sessionCoordinator.preferences,
                store: model.sessionCoordinator.keyValueStore,
                workPermit: model.sessionCoordinator.workPermit,
                reachability: model.reachability,
                backgroundTask: ReadingBackgroundTaskLive(), // CL-018: reading time commits under an assertion
                analytics: model.sessionCoordinator.analytics,
                onDismiss: { readingFlow = nil },
                onQuizPassed: { requestReviewAfterQuizPass(model, requestReview) },
                // In-reader chapter switch: name the chapter on screen, same cover id.
                onChapterChange: { readingFlow = readingFlow?.showing(chapter: $0) },
                // Ask (and its consent gate), the depth hint, and the book's preferences sheet.
                destinations: ReadingFlowDestinations(aiRepository: model.sessionCoordinator.aiRepository),
                chapterApply: chapterApplyEntry, // Reflect CTA → this chapter's Apply sheet
                reflections: model.sessionCoordinator.socialReflectionsPartBuilder // the sheet's reflections part (CL-114)
            )
            .environment(model.sessionCoordinator.audioPlayerModel)
        }
        #endif
        .sheet(isPresented: Binding(
            get: { model.showPaywall },
            set: { model.showPaywall = $0 }
        )) {
            PaywallView(model: model.sessionCoordinator.makePaywallModel(context: model.paywallContext))
        }
        // Subscription management sheet — full billing lifecycle detail and CTAs.
        .sheet(isPresented: Binding(
            get: { model.showSubscriptionManagement },
            set: { model.showSubscriptionManagement = $0 }
        )) {
            SubscriptionManagementView(
                model: model.sessionCoordinator.makeSubscriptionManagementModel(),
                onShowPaywall: {
                    model.showSubscriptionManagement = false
                    model.paywallContext = .settings
                    model.showPaywall = true
                }
            )
        }
        // Global offline banner — floats at the top; clears automatically on reconnect.
        .overlay(alignment: .top) {
            OfflineBannerView(
                isOffline: !model.reachability.isConnected,
                pendingCount: model.sessionCoordinator.syncStatus?.pendingCount ?? 0
            )
            .padding(.top, .cfSpacing8)
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.reachability.isConnected)
        }
        // Queued-action confirmation toast shown when an offline write is enqueued.
        .offlineQueuedToast(isPresented: $showQueuedToast)
        // Notification inbox — presented by the bell button in the Home toolbar
        // or by a chapterflow://notifications deep link.
        .sheet(isPresented: Binding(
            get: { model.showNotificationInbox },
            set: { model.showNotificationInbox = $0 }
        )) {
            NotificationInboxView(
                model: model.sessionCoordinator.notificationInboxModel,
                onOpenURL: { url in
                    model.showNotificationInbox = false
                    model.handle(url: url)
                }
            )
        }
        // Blocked people — the only screen where a block can be seen and lifted,
        // reached from Settings because every other surface filters the blocked
        // person out.
        .sheet(isPresented: Binding(
            get: { model.showBlockedPeople },
            set: { model.showBlockedPeople = $0 }
        )) {
            blockedPeopleSheetContent
        }
        // What's New (P10.9) — auto-presents once after an app update (self-contained).
        .whatsNewLaunchGate(onboardingCompleted: model.sessionCoordinator.preferences.onboardingCompleted)
        .celebrationOverlay(model.requiredSessionFeatureModels.celebrations) // this scope's milestones, mounted once (OD-07)
    }

    // MARK: - Tab content

    @ViewBuilder
    func tabContent(for tab: AppTab) -> some View {
        switch tab {
        case .home:
            HomeView(
                repository: model.sessionCoordinator.libraryRepository,
                bookDetailRepository: model.sessionCoordinator.bookDetailRepository,
                aiRepository: model.sessionCoordinator.aiRepository,
                preferences: model.sessionCoordinator.preferences,
                store: model.sessionCoordinator.keyValueStore,
                downloadManager: model.sessionCoordinator.activeDownloadManager,
                accountID: model.sessionCoordinator.activeAccountID,
                analytics: model.sessionCoordinator.analytics,
                workPermit: model.sessionCoordinator.workPermit,
                onOpenReader: { bookId, chapterNumber, variantFamily in
                    readingFlow = ReadingFlow(
                        bookId: bookId,
                        chapterNumber: chapterNumber,
                        variantFamily: variantFamily
                    )
                },
                // A book's paywall is the environment's `bookPaywall` (CL-169).
                onShowNotificationInbox: {
                    model.showNotificationInbox = true
                },
                today: homeTodayInputs, // AppRootView+TabContent.swift (CL-108)
                discoverBanners: discoverBanners
            )
        case .library:
            LibraryView(
                repository: model.sessionCoordinator.libraryRepository,
                bookDetailRepository: model.sessionCoordinator.bookDetailRepository,
                router: model.libraryRouter,
                aiRepository: model.sessionCoordinator.aiRepository,
                preferences: model.sessionCoordinator.preferences,
                store: model.sessionCoordinator.keyValueStore,
                downloadManager: model.sessionCoordinator.activeDownloadManager,
                accountID: model.sessionCoordinator.activeAccountID,
                analytics: model.sessionCoordinator.analytics,
                workPermit: model.sessionCoordinator.workPermit,
                notebook: model.requiredSessionFeatureModels.notebook,
                onOpenReader: { bookId, chapterNumber, variantFamily in
                    readingFlow = ReadingFlow(
                        bookId: bookId,
                        chapterNumber: chapterNumber,
                        variantFamily: variantFamily
                    )
                }
                // A book's paywall is the environment's `bookPaywall` (CL-169).
            )
        case .profile:
            // Built in AppRootView+TabContent.swift, which is also where the
            // engagement destinations it pushes are composed.
            profileTab
        case .reviews:
            ReviewsView(model: model.requiredSessionFeatureModels.reviews)
        case .settings:
            // Built in AppRootView+SettingsTab.swift.
            settingsTab
        }
    }
}

extension AppRootView {
    /// What Discover's banners open (CL-112), from this session scope's
    /// engagement surfaces: the mounted Journeys list on Profile, and the event
    /// `GET /book/events/active` said is running. `nil` without a scope.
    var discoverBanners: DiscoverBanners? {
        guard let surfaces = model.activeSessionFeatureModels?.engagementSurfaces else { return nil }
        let event = surfaces.seasonalEvent
        return DiscoverBanners(
            onShowJourneys: { [model] in
                model.selectedTab = .profile
                model.profileRouter.popToRoot()
                model.profileRouter.push(ProfileRoute.journeys)
            },
            activeEvent: { event.activeEvent },
            loadActiveEvent: { event.load() },
            onShowEvent: { [model] _ in model.handle(deepLink: .events) }
        )
    }
}

// `ReconnectingBanner` is defined in AppRootView+Banners.swift (P8.6).

// MARK: - Previews

#Preview("Invalid development configuration") {
    ConfiguredAppRootView(
        bootstrap: AppBootstrapCoordinator(
            config: AppConfig(
                apiBaseURL: "",
                cognitoRegion: "",
                cognitoUserPoolID: "",
                cognitoClientID: "",
                cognitoDomain: ""
            ),
            buildConfiguration: .debug
        )
    )
}

#Preview("Reconnecting banner") {
    ReconnectingBanner()
}

private struct SessionTransitionProgressView: View {
    let kind: SessionTransitionKind

    var body: some View {
        ProgressView(kind.visibleLabel)
            .accessibilityLabel(kind.accessibilityLabel)
    }
}
