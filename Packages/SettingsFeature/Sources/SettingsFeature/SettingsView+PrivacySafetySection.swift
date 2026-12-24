import SwiftUI
import DesignSystem

// MARK: - Privacy, safety & legal
//
// Extracted from `SettingsView.swift` to keep that file inside the 600-line
// budget when the blocked-people row was added. Same view, same section — this
// is where a user goes to find out what the app is doing with, and about, other
// people.

extension SettingsView {

    var privacyLegalSection: some View {
        Section("Privacy & Legal") {
            analyticsConsentRow
            aiProcessingConsentRow
            blockedPeopleRow

            LegalLinkRows()

            if Self.offersPrivacySettings(hasHandler: onShowPrivacySettings != nil) {
                Button {
                    onShowPrivacySettings?()
                } label: {
                    HStack {
                        Label("Privacy Settings", systemImage: "hand.raised")
                            .foregroundStyle(Color.cfLabel)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.cf(.caption))
                            .foregroundStyle(Color.cfTertiaryLabel)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Privacy Settings")
                .accessibilityHint("Control what reading partners can see on your profile")
            }
        }
    }

    /// Whether the Privacy Settings row may be shown: only when a host wired the
    /// route. No production host passes `onShowPrivacySettings` today, and a row
    /// that does nothing when tapped is not a control (the blocked-people rule).
    static func offersPrivacySettings(hasHandler: Bool) -> Bool { hasHandler }

    // MARK: - Analytics consent (CR2-…-09, OD-15)

    /// The one analytics toggle, bound to this account's consent.
    ///
    /// It shows the value the server last confirmed. While a change is in flight
    /// it shows a pending state over that value, never the value being aimed at;
    /// a change the account did not confirm is said, with Try Again. Before any
    /// server value is known it shows neither Off nor On (V4-08): the row says
    /// the opt-in is unknown and offers On and Off as a menu.
    @ViewBuilder
    var analyticsConsentRow: some View {
        if let model = settingsModel {
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                Group {
                    if model.analyticsParticipationKnown {
                        Toggle(isOn: Binding(
                            get: { model.analyticsParticipationConfirmed },
                            set: { wanted in Task { await model.setAnalyticsConsent(wanted) } }
                        )) {
                            Label("Share Usage Analytics", systemImage: "chart.bar")
                                .foregroundStyle(Color.cfLabel)
                        }
                    } else {
                        analyticsConsentUnknownMenu(model)
                    }
                }
                .disabled(model.analyticsConsentPendingTarget != nil)
                .accessibilityIdentifier("settings-analytics-consent")
                .accessibilityValue(Self.analyticsConsentAccessibilityValue(
                    confirmed: model.analyticsParticipationConfirmed,
                    known: model.analyticsParticipationKnown,
                    pending: model.analyticsConsentPendingTarget != nil
                ))
                .accessibilityHint("Applies to your ChapterFlow account, including the web app")

                Text("Applies to your ChapterFlow account, including the web app. Off unless you turn it on.")
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)

                if model.analyticsConsentPendingTarget != nil {
                    HStack(spacing: .cfSpacing8) {
                        ProgressView()
                        Text("Saving to your account…")
                            .font(.cf(.caption))
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                    .accessibilityElement(children: .combine)
                }

                if let issue = model.analyticsConsentIssue {
                    analyticsConsentIssueRow(issue, model: model)
                }
            }
        }
    }

    /// Before a server value is known: a menu whose label says the value is
    /// unknown, so the reader can still choose On or Off.
    private func analyticsConsentUnknownMenu(_ model: SettingsModel) -> some View {
        Menu {
            // The toggle's own state words, already in the catalog.
            Button(String(localized: "On")) { Task { await model.setAnalyticsConsent(true) } }
            Button(String(localized: "Off")) { Task { await model.setAnalyticsConsent(false) } }
        } label: {
            LabeledContent {
                Text(Self.analyticsConsentUnknownValue)
                    .foregroundStyle(Color.cfSecondaryLabel)
            } label: {
                Label("Share Usage Analytics", systemImage: "chart.bar")
                    .foregroundStyle(Color.cfLabel)
            }
        }
    }

    /// What the row says, and speaks, before any server value is known.
    static var analyticsConsentUnknownValue: String {
        String(
            localized: "Not known yet",
            comment: "Analytics opt-in value before the account's setting has been read. Neither On nor Off."
        )
    }

    /// The toggle's spoken value: the confirmed state, "Saving" while a change
    /// is in flight — never the target — and unknown before any server value.
    static func analyticsConsentAccessibilityValue(confirmed: Bool, known: Bool = true, pending: Bool) -> String {
        if pending { return String(localized: "Saving") }
        guard known else { return analyticsConsentUnknownValue }
        return confirmed ? String(localized: "On") : String(localized: "Off")
    }

    /// What Settings says about a consent change the account did not confirm.
    static func analyticsConsentIssueMessage(_ issue: AnalyticsConsentIssue) -> String {
        switch issue {
        case .optInNotConfirmed:
            return String(localized: """
            Your ChapterFlow account didn't confirm the change, so usage analytics is still off.
            """)
        case .optOutNotSaved:
            return String(localized: """
            This device stopped collecting usage analytics, but your ChapterFlow account setting wasn't updated.
            """)
        }
    }

    private func analyticsConsentIssueRow(_ issue: AnalyticsConsentIssue, model: SettingsModel) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Text(Self.analyticsConsentIssueMessage(issue))
                .font(.cf(.caption))
                .foregroundStyle(Color.cfStateWarning)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try Again") {
                Task { await model.retryAnalyticsConsent() }
            }
            .font(.cf(.caption))
            .accessibilityIdentifier("settings-analytics-consent-retry")
            .accessibilityHint("Sends your analytics choice to your ChapterFlow account again")
        }
    }

    // MARK: - AI processing consent (V2-13)

    /// Shown once the agreement is withdrawn. One agreement covers all three
    /// features, so all three need it again.
    static let aiConsentWithdrawnMessage = String(localized: "AI processing consent withdrawn. Ask the Book, reflection feedback and new scenarios will need your consent again.")

    /// What VoiceOver says the withdraw button does.
    static let aiConsentWithdrawHint = String(localized: "Ask the Book, reflection feedback and new scenarios will need your consent again")

    /// Withdraws the AI-processing consent that Ask the Book, reflection feedback
    /// and new scenarios share. Offered only while the account has agreed, so it
    /// never appears as a control that has nothing to do.
    @ViewBuilder
    var aiProcessingConsentRow: some View {
        if let model = settingsModel {
            if model.aiProcessingConsentGranted {
                Button(role: .destructive) {
                    model.withdrawAIProcessingConsent()
                } label: {
                    Label("Withdraw AI Processing Consent", systemImage: "sparkles")
                }
                .accessibilityIdentifier("settings-withdraw-ai-consent")
                .accessibilityHint(Self.aiConsentWithdrawHint)
            } else if model.aiProcessingConsentWithdrawn {
                Text(Self.aiConsentWithdrawnMessage)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Whether the blocked-people row may be shown.
    ///
    /// A pure function of the wiring so the rule can be asserted without
    /// rendering anything: this row is the only reachable way back to somebody
    /// the user blocked — every other surface filters them out — so an unwired
    /// row would be a dead end wearing the clothes of the remedy.
    static func offersBlockedPeople(hasHandler: Bool) -> Bool { hasHandler }

    @ViewBuilder
    var blockedPeopleRow: some View {
        if Self.offersBlockedPeople(hasHandler: onShowBlockedPeople != nil) {
            Button {
                onShowBlockedPeople?()
            } label: {
                HStack {
                    Label("Blocked People", systemImage: "hand.raised.slash")
                        .foregroundStyle(Color.cfLabel)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings-blocked-people")
            .accessibilityLabel("Blocked People")
            .accessibilityHint("See who you've blocked and unblock them")
        }
    }
}

// MARK: - Legal links

/// The four legal pages, from the same ``LegalURL`` constants, for signed-in
/// Settings and guest Settings alike (OD-21: no second set of URLs).
struct LegalLinkRows: View {
    var body: some View {
        Link(destination: LegalURL.privacy) {
            Label("Privacy Policy", systemImage: "lock.shield")
                .foregroundStyle(Color.cfLabel)
        }
        .accessibilityLabel("Open Privacy Policy in browser")

        Link(destination: LegalURL.terms) {
            Label("Terms of Service", systemImage: "doc.text")
                .foregroundStyle(Color.cfLabel)
        }
        .accessibilityLabel("Open Terms of Service in browser")

        Link(destination: LegalURL.refund) {
            Label("Refund Policy", systemImage: "arrow.uturn.backward.circle")
                .foregroundStyle(Color.cfLabel)
        }
        .accessibilityLabel("Open Refund Policy in browser")

        Link(destination: LegalURL.dataRights) {
            Label("Data Rights", systemImage: "person.badge.shield.checkmark")
                .foregroundStyle(Color.cfLabel)
        }
        .accessibilityLabel("Open Data Rights page in browser")
    }
}
