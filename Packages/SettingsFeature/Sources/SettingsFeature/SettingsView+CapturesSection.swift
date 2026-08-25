import SwiftUI
import DesignSystem

// MARK: - Captures
//
// The durable way in to everything the Share and Action extensions saved.
//
// Extracted from `SettingsView.swift` for the same reason the Privacy & Safety
// section was: that file is inside a 600-line budget and the rule is to
// extract, never to raise it.
//
// Why this row exists at all: the captures screen used to be reachable only
// from the banner the app draws after an import. That banner appears once per
// drain and fades after five seconds when the drain only imported, so a capture
// that arrived while the reader was looking elsewhere landed somewhere with no
// route to it. A destination that exists and cannot be reached is not a
// destination.

extension SettingsView {

    @ViewBuilder
    var capturesSection: some View {
        if Self.offersCaptures(hasHandler: onShowCaptures != nil) {
            Section {
                capturesRow
            } header: {
                Text("Captures")
            } footer: {
                // Says where they are and what they are, and stops. Filing a
                // capture into a book needs a book and a chapter the capture
                // does not carry (D2-NOTEBOOK-SCOPE), so nothing here implies
                // it. The whole section is withheld rather than the row alone:
                // a heading and an explanation above no row would announce a
                // surface the reader still could not open.
                Text("Text and links you send to ChapterFlow from other apps wait here, on this device, under your account.")
            }
        }
    }

    /// Whether the captures row may be shown.
    ///
    /// A pure function of the wiring so the rule can be asserted without
    /// rendering anything, and the same rule the blocked-people row follows:
    /// this is the only permanent route to the captures screen, so a row that
    /// did nothing would be a dead end wearing the clothes of the remedy
    /// (AGENTS §14).
    static func offersCaptures(hasHandler: Bool) -> Bool { hasHandler }

    /// The number the row shows beside its title, or `nil` for no badge.
    ///
    /// Measured, never guessed. `nil` in means no import has been run yet this
    /// launch — which is "not looked", not "nothing waiting" — and a badge
    /// drawn from it would be an invented zero. A measured zero draws no badge
    /// either: there is nothing waiting to report.
    static func capturesBadge(waitingCount: Int?) -> Int? {
        guard let waitingCount, waitingCount > 0 else { return nil }
        return waitingCount
    }

    var capturesRow: some View {
        Button {
            onShowCaptures?()
        } label: {
            HStack {
                Label("Captures", systemImage: "tray.full")
                    .foregroundStyle(Color.cfLabel)
                Spacer()
                capturesBadgeView
                Image(systemName: "chevron.right")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-captures")
        .accessibilityLabel(capturesAccessibilityLabel)
        .accessibilityHint("Shows everything you saved to ChapterFlow from other apps")
    }

    @ViewBuilder
    private var capturesBadgeView: some View {
        if let waiting = Self.capturesBadge(waitingCount: capturesWaitingCount) {
            Text("\(waiting)")
                .font(.cfSubheadline.weight(.semibold))
                .foregroundStyle(Color.cfAccent)
                .padding(.horizontal, .cfSpacing8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.cfAccent.opacity(0.12)))
        }
    }

    /// Built as `Text` rather than a `String` helper so both branches stay
    /// `LocalizedStringKey` literals the extractor can see.
    private var capturesAccessibilityLabel: Text {
        if let waiting = Self.capturesBadge(waitingCount: capturesWaitingCount) {
            Text("Captures, \(waiting) waiting")
        } else {
            Text("Captures")
        }
    }
}
