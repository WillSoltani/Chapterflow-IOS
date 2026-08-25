import SwiftUI
import AuthKit
import SettingsFeature
import SocialFeature

// MARK: - Settings tab
//
// Extracted from `AppRootView.swift`, which was at the 600-line ceiling, so the
// blocked-people route could be wired without raising it.

extension AppRootView {

    var settingsTab: some View {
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
            // The only reachable way back to somebody the user blocked: every
            // other surface filters them out, including the partner screen the
            // app's one Unblock control lives on. SettingsFeature cannot see
            // SocialFeature, so the route is composed here.
            onShowBlockedPeople: { model.showBlockedPeople = true },
            // The permanent route to the captures surface. The drain banner is
            // a receipt that fades; this row does not, so a capture imported
            // while the reader was elsewhere is still reachable tomorrow. The
            // count is whatever the last drain MEASURED as waiting — `nil`
            // before any drain, which draws no badge rather than a made-up zero.
            capturesWaitingCount: model.capturesWaitingCount,
            onShowCaptures: { model.presentCapturedItems() },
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

    /// The blocked list, presented over Settings.
    var blockedPeopleSheetContent: some View {
        NavigationStack {
            BlockedPeopleView(repository: model.sessionCoordinator.socialRepository)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { model.showBlockedPeople = false }
                            .accessibilityLabel("Close blocked people")
                    }
                }
        }
    }
}
