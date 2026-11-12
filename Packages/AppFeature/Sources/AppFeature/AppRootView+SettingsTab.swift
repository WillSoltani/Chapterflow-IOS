import SwiftUI
import AuthKit
import PaywallFeature
import SettingsFeature
import SocialFeature

// MARK: - Settings tab
//
// Extracted from `AppRootView.swift`, which was at the 600-line ceiling, so the
// blocked-people route could be wired without raising it.

extension AppRootView {

    var settingsTab: some View {
        let entitlementService = model.sessionCoordinator.entitlementService
        return SettingsView(
            // The server's plan, never a Bool default: an unconfirmed plan shows
            // "couldn't confirm" with Retry, not Free + Upgrade (CL-049).
            planState: SettingsPlanState(
                entitlementService.planAuthority,
                currentPeriodEnd: entitlementService.currentPeriodEnd,
                cancelAtPeriodEnd: entitlementService.cancelAtPeriodEnd
            ),
            onRetryPlan: { [weak entitlementService] in
                Task { await entitlementService?.refresh() }
            },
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
            onRetryHeldWrites: { await model.sessionCoordinator.retryHeldWrites() },
            heldWritesRetryIsOffline: !model.reachability.isConnected,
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

// MARK: - Plan state mapping

extension SettingsPlanState {
    /// Settings' view of `EntitlementService.planAuthority` (CL-049). The period
    /// fields are read only for a server-confirmed Pro.
    init(_ authority: EntitlementPlanAuthority, currentPeriodEnd: Date?, cancelAtPeriodEnd: Bool?) {
        switch authority {
        case .unknown:
            self = .unknown
        case .free(let remainingFreeStarts):
            self = .free(remainingFreeStarts: remainingFreeStarts)
        case .pro(let isActive):
            self = .pro(isActive: isActive, currentPeriodEnd: currentPeriodEnd, cancelAtPeriodEnd: cancelAtPeriodEnd)
        }
    }
}
