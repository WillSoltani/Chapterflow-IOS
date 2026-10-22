import SwiftUI
import AuthKit
import CoreKit
import DesignSystem
import Persistence
import SettingsFeature

// MARK: - The one post-onboarding analytics prompt (OD-15, CR2-…-09 invariant 6)

/// When the analytics-consent prompt may appear. Pure, so the rule is pinned
/// without a view (`AnalyticsConsentPromptGateTests`).
///
/// - Only right after onboarding completes in THIS session: the gate must have
///   seen the account with onboarding incomplete, then complete. A launch where
///   onboarding was already complete never qualifies.
/// - At most once per account per session (the once-guard); across launches the
///   recorded decision ("Allow" or "Not now") is what stops it.
/// - Never for a guest: a guest has no account to observe.
/// - Only when no decision is known: none recorded on this device, and the
///   server's read says "absent". A failed read is unknown, so it does not ask.
struct AnalyticsConsentPromptGate: Equatable {

    /// What the root can see about the signed-in account right now.
    enum Observation: Equatable {
        /// A guest, signed out, or no account scope is active yet.
        case noAccount
        case account(namespace: String, onboardingCompleted: Bool)
    }

    private var sawOnboardingIncomplete: Set<String> = []
    private var prompted: Set<String> = []

    /// Feeds one observation. Returns the account namespace that has just become
    /// eligible to be asked, or `nil`. Each namespace is returned at most once.
    mutating func observe(_ observation: Observation) -> String? {
        guard case let .account(namespace, completed) = observation else { return nil }
        guard completed else {
            sawOnboardingIncomplete.insert(namespace)
            return nil
        }
        guard sawOnboardingIncomplete.contains(namespace), !prompted.contains(namespace) else { return nil }
        prompted.insert(namespace)
        return namespace
    }

    /// Whether an eligible account is actually asked, given what is known.
    static func shouldPresent(
        localDecisionRecorded: Bool,
        server: AnalyticsParticipationRecord?
    ) -> Bool {
        guard !localDecisionRecorded else { return false }
        return server == .absent
    }
}

/// The account a shown prompt belongs to.
private struct AnalyticsConsentPromptRequest: Identifiable {
    let id: String
    let settings: SettingsModel
}

/// Mounts the prompt over the ready root.
///
/// It cannot stack with What's New (`AppRootView+WhatsNew.swift`): that gate
/// decides once, when the shell first appears, and only for a launch where
/// onboarding was ALREADY complete, which is exactly the launch this prompt
/// never asks on.
private struct AnalyticsConsentPromptModifier: ViewModifier {
    let model: AppModel

    @State private var gate = AnalyticsConsentPromptGate()
    @State private var request: AnalyticsConsentPromptRequest?

    /// Lets the onboarding cover finish dismissing before a sheet is presented
    /// from the same window.
    private static let settle: Duration = .milliseconds(600)

    func body(content: Content) -> some View {
        content
            .onChange(of: observation, initial: true) { _, now in
                guard let namespace = gate.observe(now),
                      let settings = model.activeSessionFeatureModels?.settings else { return }
                Task { @MainActor in
                    let server = await settings.readServerAnalyticsParticipation()
                    guard AnalyticsConsentPromptGate.shouldPresent(
                        localDecisionRecorded: settings.analyticsConsentDecisionRecorded,
                        server: server
                    ) else { return }
                    try? await Task.sleep(for: Self.settle)
                    // Still the same account, still signed in.
                    guard observation == now else { return }
                    request = AnalyticsConsentPromptRequest(id: namespace, settings: settings)
                }
            }
            .sheet(item: $request, onDismiss: nil) { request in
                AnalyticsConsentPromptView(settings: request.settings) {
                    self.request = nil
                }
            }
    }

    private var observation: AnalyticsConsentPromptGate.Observation {
        guard !model.isGuestMode,
              model.hasActiveMatchingSessionScope,
              let scope = model.activeSessionScope,
              let preferences = scope.graph?.preferences else { return .noAccount }
        return .account(
            namespace: scope.context.storageNamespace,
            onboardingCompleted: preferences.onboardingCompleted
        )
    }
}

/// "Allow" runs the Settings opt-in (granted only once the server echoes it);
/// "Not now" records that the account was asked and sends nothing. Dismissing
/// the sheet any other way is "Not now".
struct AnalyticsConsentPromptView: View {
    let settings: SettingsModel
    let onFinish: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: .cfSpacing16) {
                Image(systemName: "chart.bar")
                    .font(.cf(.titleXL))
                    .foregroundStyle(Color.cfAccent)
                    .accessibilityHidden(true)

                Text("Help Improve ChapterFlow")
                    .font(.cf(.title))
                    .foregroundStyle(Color.cfLabel)
                    .accessibilityAddTraits(.isHeader)

                Text("Share usage analytics so we can see which features help readers. This applies to your ChapterFlow account, including the web app. You can change it any time in Settings.")
                    .font(.cf(.body))
                    .foregroundStyle(Color.cfLabel)
                    .fixedSize(horizontal: false, vertical: true)

                if settings.analyticsConsentIssue == .optInNotConfirmed {
                    Text("Your ChapterFlow account didn't confirm the change, so usage analytics is still off.")
                        .font(.cf(.body))
                        .foregroundStyle(Color.cfStateWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.cfSpacing24)
        }
        .safeAreaInset(edge: .bottom) { buttons }
        .background(Color.cfGroupedBackground)
        .interactiveDismissDisabled(isSaving)
        .onDisappear {
            // Swipe-down is "Not now". A no-op once a decision exists.
            Task { await settings.recordAnalyticsConsentAsked() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("analytics-consent-prompt")
        .presentationDetents([.medium, .large])
    }

    private var isSaving: Bool { settings.analyticsConsentPendingTarget != nil }

    private var buttons: some View {
        VStack(spacing: .cfSpacing12) {
            Button {
                Task {
                    await settings.setAnalyticsConsent(true)
                    if settings.analyticsParticipationConfirmed { onFinish() }
                }
            } label: {
                Group {
                    if isSaving {
                        ProgressView()
                    } else {
                        Text(settings.analyticsConsentIssue == nil ? "Allow" : "Try Again")
                    }
                }
                .font(.cf(.headline))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.cfAccent)
            .controlSize(.large)
            .disabled(isSaving)
            .accessibilityIdentifier("analytics-consent-allow")

            Button {
                Task {
                    await settings.recordAnalyticsConsentAsked()
                    onFinish()
                }
            } label: {
                Text("Not Now")
                    .font(.cf(.headline))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isSaving)
            .accessibilityIdentifier("analytics-consent-not-now")
        }
        .padding(.horizontal, .cfSpacing24)
        .padding(.vertical, .cfSpacing12)
        .background(Color.cfGroupedBackground)
    }
}

extension View {
    /// The one post-onboarding analytics prompt. See ``AnalyticsConsentPromptGate``.
    func analyticsConsentPrompt(_ model: AppModel) -> some View {
        modifier(AnalyticsConsentPromptModifier(model: model))
    }
}

#if DEBUG
#Preview("Analytics consent prompt") {
    Text("Shelf")
        .sheet(isPresented: .constant(true)) {
            AnalyticsConsentPromptView(settings: .analyticsPromptPreview(), onFinish: {})
        }
}

#Preview("Analytics consent prompt — AX5") {
    Text("Shelf")
        .sheet(isPresented: .constant(true)) {
            AnalyticsConsentPromptView(settings: .analyticsPromptPreview(), onFinish: {})
                .dynamicTypeSize(.accessibility5)
        }
}

private extension SettingsModel {
    @MainActor
    static func analyticsPromptPreview() -> SettingsModel {
        guard let identity = SessionIdentity(
            subject: "analytics-prompt-preview",
            username: "preview-reader",
            email: nil,
            source: .hermeticUITest
        ), case let .valid(config) = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowPreview",
            cognitoClientID: "ChapterFlowPreviewClient1234567890",
            cognitoDomain: "chapterflow-preview.auth.us-east-1.amazoncognito.com"
        ).validate() else {
            preconditionFailure("Static preview identity must be valid")
        }
        return SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "preview.analytics.prompt")),
            onSignOut: {},
            accountContext: AccountContext(identity: identity, config: config)
        )
    }
}
#endif
