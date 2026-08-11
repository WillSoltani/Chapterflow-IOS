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
                    model.triggerForegroundSync()
                    model.drainExtensionOutbox()
                    Task { await model.appConfigService.refresh() } // re-check gate on foreground
                case .background:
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
            .onChange(of: intentStore.pendingDeepLink) { _, link in
                guard let link else { return }
                intentStore.pendingDeepLink = nil
                model.handle(deepLink: link)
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
        authGatedContent
    }

    @ViewBuilder
    private var authGatedContent: some View {
        switch model.session.authState {
        case .unknown:
            if model.isCoordinatingSignOut {
                SessionTransitionProgressView(kind: .signingOut)
            } else {
                ProgressView()
                    .accessibilityLabel("Loading")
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
                        .sheet(isPresented: .constant(model.session.authState == .reauthRequired)) {
                            ReauthView(sessionManager: model.session)
                                .interactiveDismissDisabled(true)
                        }
                        .overlay(alignment: .top) {
                            if model.session.authState == .reconnecting {
                                ReconnectingBanner()
                                    .animation(.spring, value: model.session.authState)
                            }
                        }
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

    // `guestTabView` / `guestTabShell` are defined in AppRootView+TabContent.swift (WP-NAV-02).

    // MARK: - Main tab view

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
                analytics: model.sessionCoordinator.analytics,
                onDismiss: { readingFlow = nil },
                onQuizPassed: { requestReviewAfterQuizPass(model, requestReview) }
            )
        }
        #endif
        .sheet(isPresented: Binding(
            get: { model.showPaywall },
            set: { model.showPaywall = $0 }
        )) {
            PaywallView(model: model.sessionCoordinator.makePaywallModel(context: model.paywallContext))
        }
        // Gift-claim sheet — presented when a chapterflow://gift/{code} deep link
        // lands or the user taps "Redeem Gift Code" from the Profile tab.
        .sheet(isPresented: Binding(
            get: { model.pendingGiftCode != nil },
            set: { if !$0 { model.pendingGiftCode = nil } }
        )) {
            if let code = model.pendingGiftCode {
                GiftClaimView(
                    code: code,
                    repository: model.sessionCoordinator.socialRepository,
                    onClaimed: { model.pendingGiftCode = nil }
                )
            }
        }
        // Referral links activate the existing referral flow directly rather
        // than leaving the exact code behind an unselected NavigationLink.
        .sheet(isPresented: Binding(
            get: { !model.pendingReferralCode.isEmpty },
            set: { if !$0 { model.pendingReferralCode = "" } }
        )) {
            if !model.pendingReferralCode.isEmpty {
                referralSheetContent
            }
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
        // Extension inbox banner: shown when the Share/Action extension saved items.
        .overlay(alignment: .top) {
            if model.showExtensionInboxBanner {
                ExtensionInboxBanner(count: model.extensionInboxCount)
                    .padding(.top, .cfSpacing8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task {
                        try? await Task.sleep(for: .seconds(3))
                        withAnimation(.spring) { model.showExtensionInboxBanner = false }
                    }
            }
        }
        .animation(.spring, value: model.showExtensionInboxBanner)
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
        // What's New (P10.9) — auto-presents once after an app update (self-contained).
        .whatsNewLaunchGate(onboardingCompleted: model.sessionCoordinator.preferences.onboardingCompleted)
    }

    // MARK: - Tab content

    @ViewBuilder
    // swiftlint:disable:next function_body_length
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
                onShowPaywall: {
                    model.paywallContext = .lockedFeature(featureName: "Book")
                    model.showPaywall = true
                },
                onShowNotificationInbox: {
                    model.showNotificationInbox = true
                }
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
                },
                onShowPaywall: {
                    model.paywallContext = .lockedFeature(featureName: "Book")
                    model.showPaywall = true
                }
            )
        case .profile:
            ProfileView(
                repository: model.sessionCoordinator.socialRepository,
                pendingPairAcceptCode: $model.pendingPairAcceptCode,
                pendingReferralCode: $model.pendingReferralCode
            )
        case .reviews:
            ReviewsView(model: model.requiredSessionFeatureModels.reviews)
        case .settings:
            SettingsView(
                isPro: model.sessionCoordinator.entitlementService.isPro,
                remainingFreeStarts: model.sessionCoordinator.entitlementService.remainingFreeStarts,
                currentPeriodEnd: model.sessionCoordinator.entitlementService.currentPeriodEnd,
                cancelAtPeriodEnd: model.sessionCoordinator.entitlementService.cancelAtPeriodEnd,
                onShowPaywall: {
                    model.paywallContext = .settings
                    model.showPaywall = true
                },
                onManageSubscription: {
                    model.showSubscriptionManagement = true
                },
                pushStatus: model.sessionCoordinator.apnsManager.pushStatus,
                pushRegistrationState: model.sessionCoordinator.apnsManager.registrationState,
                pushRegistrationError: model.sessionCoordinator.apnsManager.registrationError,
                onManagePushSettings: {
                    #if canImport(UIKit)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Task { await UIApplication.shared.open(url) }
                    }
                    #endif
                },
                onRetryPushRegistration: {
                    await model.sessionCoordinator.apnsManager.retryRegistration()
                },
                notificationSettingsModel: model.sessionCoordinator.notificationSettingsModel,
                settingsModel: model.requiredSessionFeatureModels.settings,
                syncStatus: model.sessionCoordinator.syncStatus,
                userEmail: model.displayName.isEmpty ? nil : {
                    if let token = model.session.currentIdToken(),
                       let profile = UserProfile.from(idToken: token) {
                        return profile.email
                    }
                    return nil
                }(),
                onSignOut: { await model.signOut() }
            )
        }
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
