import SwiftUI
import Observation
import DesignSystem

// MARK: - Consent token

/// Proof that the reader tapped I Agree in ``PairingConsentView`` in the
/// presentation that is about to send a pairing request (CL-033, OD-20).
///
/// `SocialRepository.createInvite(consent:)` and
/// `acceptInvite(code:consent:)` require one, so neither pairing POST can be
/// written without passing through the consent sheet. It is minted in exactly
/// one place, ``PairingConsentGate/agree()`` (a source scan in
/// `PairingConsentGateTests` pins that), and it is never persisted: consent
/// is per presentation, and a stored flag could be replayed by a later screen
/// that never showed the sheet.
public struct PairingConsent: Sendable {
    // No stored state and no public initialiser: the synthesized `init()` is
    // internal, so only this module mints one (the gate below), and tests
    // reach it through `@testable import`.
}

// MARK: - Consent gate

/// Holds one screen presentation's pairing consent.
///
/// A screen that can send a pairing request owns one gate in its `@State`, so
/// the gate lives exactly as long as that presentation: dismissing the screen
/// and opening it again asks again. ``perform(_:)`` runs the request at once
/// when the reader has already agreed in this presentation, and otherwise
/// shows ``PairingConsentView`` and holds the request. The held request starts
/// only once the consent sheet has closed after I Agree
/// (``consentSheetDidClose()``), so nothing it presents collides with the
/// closing sheet. Decline, or closing the sheet any other way, drops it:
/// nothing is sent.
@Observable
@MainActor
public final class PairingConsentGate {

    /// Whether the consent sheet is (to be) on screen.
    public private(set) var isAsking = false

    /// This presentation's consent, once the reader agreed. In memory only.
    private var granted: PairingConsent?

    /// The request waiting for an answer, if any.
    private var pending: (@MainActor (PairingConsent) async -> Void)?

    public init() {}

    /// Whether the reader agreed in this presentation.
    public var hasAgreed: Bool { granted != nil }

    /// Runs `request` with this presentation's consent, asking first when the
    /// reader has not agreed yet. A second call while the sheet is up replaces
    /// the held request: one answer, one request.
    public func perform(_ request: @escaping @MainActor (PairingConsent) async -> Void) async {
        if let granted {
            await request(granted)
            return
        }
        pending = request
        isAsking = true
    }

    /// I Agree: records consent for this presentation and closes the sheet.
    /// The held request starts in ``consentSheetDidClose()``.
    public func agree() {
        guard isAsking else { return }
        granted = granted ?? PairingConsent()
        isAsking = false
    }

    /// Decline, or the sheet was swiped away without an answer: the held
    /// request is dropped and nothing is sent.
    public func decline() {
        guard isAsking else { return }
        pending = nil
        isAsking = false
    }

    /// The consent sheet has finished closing. Starts the held request when the
    /// reader agreed, and drops it otherwise. Returns the started request so a
    /// caller can await it.
    @discardableResult
    public func consentSheetDidClose() -> Task<Void, Never>? {
        guard let request = pending else { return nil }
        pending = nil
        guard let granted, !isAsking else { return nil }
        return Task { await request(granted) }
    }
}

// MARK: - Presentation

extension View {
    /// Presents ``PairingConsentView`` whenever `gate` asks, treats any close
    /// other than I Agree as Decline, and starts the held request once the
    /// sheet has closed.
    ///
    /// This is the one production construction site of `PairingConsentView(`,
    /// so every pairing consent (accept and invite) passes through this file.
    public func pairingConsent(_ gate: PairingConsentGate, partnerDisplayName: String? = nil) -> some View {
        sheet(
            isPresented: Binding(
                get: { gate.isAsking },
                set: { if !$0 { gate.decline() } }
            ),
            onDismiss: { gate.consentSheetDidClose() }
        ) {
            PairingConsentView(
                partnerDisplayName: partnerDisplayName,
                onConsent: { gate.agree() },
                onDecline: { gate.decline() }
            )
        }
    }
}

// MARK: - Consent view

/// Explicit consent step required before any reading-pair invitation is accepted or sent.
///
/// Apple Guideline 1.2 mandates a clear consent flow whenever the app enables
/// user-to-user contact. This view explains what pairing does, surfaces the Code
/// of Conduct, and requires an affirmative "I Agree" tap — dismissal alone is not
/// treated as consent. It is presented through ``SwiftUI/View/pairingConsent(_:partnerDisplayName:)``.
public struct PairingConsentView: View {

    let partnerDisplayName: String?
    let onConsent: () -> Void
    let onDecline: () -> Void

    @Environment(\.dismiss) private var dismiss

    public init(
        partnerDisplayName: String?,
        onConsent: @escaping () -> Void,
        onDecline: @escaping () -> Void
    ) {
        self.partnerDisplayName = partnerDisplayName
        self.onConsent = onConsent
        self.onDecline = onDecline
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: .cfSpacing24) {
                    iconHeader
                    titleText
                    bulletList
                    conductNote
                    Spacer(minLength: .cfSpacing16)
                    actionButtons
                }
                .padding(.horizontal, .cfSpacing24)
                .padding(.vertical, .cfSpacing32)
            }
            .background(Color.cfGroupedBackground)
            .navigationTitle("Reading Partner Request")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }

    // MARK: - Sub-views

    private var iconHeader: some View {
        ZStack {
            Circle()
                .fill(Color.cfAccent.opacity(0.12))
                .frame(width: 80, height: 80)
            Image(systemName: "person.2.fill")
                .font(.system(size: 32))
                .foregroundStyle(Color.cfAccent)
        }
    }

    private var titleText: some View {
        VStack(spacing: .cfSpacing8) {
            Text("Pair with \(partnerDisplayName ?? "this reader")?")
                .font(.cfTitle2)
                .foregroundStyle(Color.cfLabel)
                .multilineTextAlignment(.center)

            Text("Pairing lets you share your reading journey with another person.")
                .font(.cfBody)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
    }

    private var bulletList: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            bulletRow(icon: "chart.bar.fill", text: "See each other's reading progress and streaks")
            // The only cap is the server's: one nudge per partner per day
            // (`me/pairs/[partnerId]/nudge/route.ts:30-33`).
            bulletRow(icon: "bell.badge.fill", text: "Send and receive reading nudges (one nudge per partner per day)")
            bulletRow(icon: "person.crop.circle.fill", text: "View each other's public profiles")
            bulletRow(icon: "xmark.circle.fill", text: "Either partner can leave at any time")
        }
        .padding(.cfSpacing16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
    }

    private func bulletRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: icon)
                .font(.cfBody)
                .foregroundStyle(Color.cfAccent)
                .frame(width: 20)
            Text(text)
                .font(.cfBody)
                .foregroundStyle(Color.cfLabel)
        }
    }

    private var conductNote: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Label("Code of Conduct", systemImage: "shield.checkered")
                .font(.cfSubheadline.weight(.medium))
                .foregroundStyle(Color.cfLabel)
            Text(
                "By pairing you agree to treat your partner respectfully. " +
                "Harassment, inappropriate nudges, or misuse of social features " +
                "may result in a block, report, or account suspension. " +
                "Use the ••• menu on any profile to block or report a user."
            )
            .font(.cfCaption)
            .foregroundStyle(Color.cfSecondaryLabel)
        }
        .padding(.cfSpacing16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius16))
    }

    private var actionButtons: some View {
        VStack(spacing: .cfSpacing12) {
            Button {
                onConsent()
                dismiss()
            } label: {
                Text("I Agree — Pair Up")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, .cfSpacing12)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Agree and start pairing")

            Button("Decline", role: .cancel) {
                onDecline()
                dismiss()
            }
            .foregroundStyle(Color.cfSecondaryLabel)
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("PairingConsentView — light") {
    PairingConsentView(
        partnerDisplayName: "Reading Partner",
        onConsent: {},
        onDecline: {}
    )
}

#Preview("PairingConsentView — dark") {
    PairingConsentView(
        partnerDisplayName: "Reading Partner",
        onConsent: {},
        onDecline: {}
    )
    .preferredColorScheme(.dark)
}

#Preview("PairingConsentView — XXL text") {
    PairingConsentView(
        partnerDisplayName: "Reading Partner",
        onConsent: {},
        onDecline: {}
    )
    .dynamicTypeSize(.accessibility3)
}
#endif
