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
            blockedPeopleRow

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

            Button {
                onShowPrivacySettings?()
            } label: {
                HStack {
                    Label("Privacy Settings", systemImage: "hand.raised")
                        .foregroundStyle(Color.cfLabel)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfTertiaryLabel)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Privacy Settings")
            .accessibilityHint("Control what reading partners can see on your profile")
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
                        .font(.cfCaption)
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
