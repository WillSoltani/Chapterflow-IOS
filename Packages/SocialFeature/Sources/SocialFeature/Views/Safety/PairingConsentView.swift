import SwiftUI
import Observation
import CoreKit
import DesignSystem
import Networking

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

// MARK: - Code of Conduct source (OD-20)

/// The two `/book/me/terms` calls the pairing consent needs.
///
/// Production builds it over the session's ``SocialRepository``
/// (``init(repository:)``), whose protocol-extension default fails closed, so a
/// conformer without a terms client can never read as "not required".
public struct PairingConductTerms: Sendable {
    let fetchStatus: @Sendable () async throws -> TermsAcceptanceStatus
    let accept: @Sendable (TermsAcceptanceBody) async throws -> TermsAcceptanceStatus

    /// The terms GET and POST of `repository`.
    public init(repository: any SocialRepository) {
        fetchStatus = { try await repository.fetchTermsStatus() }
        accept = { try await repository.acceptTerms($0) }
    }

    init(
        fetchStatus: @escaping @Sendable () async throws -> TermsAcceptanceStatus,
        accept: @escaping @Sendable (TermsAcceptanceBody) async throws -> TermsAcceptanceStatus
    ) {
        self.fetchStatus = fetchStatus
        self.accept = accept
    }

    /// No source at all: every check is unknown, so nothing can be agreed.
    static let unavailable = PairingConductTerms(
        fetchStatus: { throw ConductStatusUnavailable() },
        accept: { _ in throw ConductStatusUnavailable() }
    )
}

/// What the pairing consent knows about this reader's Code of Conduct (OD-20).
public enum PairingConductStatus: Equatable, Sendable {
    /// `GET /book/me/terms` is in flight.
    case checking
    /// The server reports Conduct accepted: I Agree records pairing consent
    /// only, exactly as before this gate existed.
    case notRequired
    /// Conduct must be accepted first; I Agree sends exactly this request.
    case required(TermsAcceptanceBody)
    /// `POST /book/me/terms` is in flight with this request.
    case recording(TermsAcceptanceBody)
    /// Unknown, or the acceptance did not land: I Agree is unavailable and
    /// Retry re-checks. Never read as "not required".
    case failed(UserFacingError)

    /// Whether I Agree can act now.
    public var allowsAgreement: Bool {
        switch self {
        case .notRequired, .required: true
        case .checking, .recording, .failed: false
        }
    }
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
///
/// ### Code of Conduct (OD-20)
///
/// Each time the sheet asks, the gate reads `GET /book/me/terms`. When Conduct
/// is required, I Agree first sends one `POST /book/me/terms` with
/// `documents == ["conduct"]` and the GET's version, and consent exists only
/// after a `200` reporting Conduct no longer required. A `409`
/// `terms_version_mismatch` re-reads the status and waits for a new tap; any
/// other failure, an absent route, a missing flag or a `200` still requiring
/// Conduct holds the sheet with Retry. Terms of Service are never recorded
/// here, and a recorded Conduct never skips the sheet.
@Observable
@MainActor
public final class PairingConsentGate {

    /// Whether the consent sheet is (to be) on screen.
    public private(set) var isAsking = false

    /// This presentation's Code of Conduct status, as the server last answered.
    public private(set) var conduct: PairingConductStatus = .checking

    /// This presentation's consent, once the reader agreed. In memory only.
    private var granted: PairingConsent?

    /// The request waiting for an answer, if any.
    private var pending: (@MainActor (PairingConsent) async -> Void)?

    /// Where the Conduct status is read and recorded.
    @ObservationIgnored var conductTerms: PairingConductTerms

    /// The status read the latest check started; an older answer is dropped.
    @ObservationIgnored private var checkGeneration = 0

    /// A gate with no Conduct source: it fails closed until a screen supplies
    /// one through ``perform(conduct:_:)``.
    public init() {
        conductTerms = .unavailable
    }

    /// Whether the reader agreed in this presentation.
    public var hasAgreed: Bool { granted != nil }

    /// ``perform(_:)`` with the Conduct source of the screen that owns the gate.
    public func perform(
        conduct terms: PairingConductTerms,
        _ request: @escaping @MainActor (PairingConsent) async -> Void
    ) async {
        conductTerms = terms
        await perform(request)
    }

    /// Runs `request` with this presentation's consent, asking first when the
    /// reader has not agreed yet. A second call while the sheet is up replaces
    /// the held request: one answer, one request.
    public func perform(_ request: @escaping @MainActor (PairingConsent) async -> Void) async {
        if let granted {
            await request(granted)
            return
        }
        pending = request
        guard !isAsking else { return }
        isAsking = true
        await checkConduct()
    }

    /// I Agree. With Conduct not required it records consent for this
    /// presentation and closes the sheet; the held request starts in
    /// ``consentSheetDidClose()``. With Conduct required it sends the one
    /// acceptance `POST` and returns its task; consent follows only a
    /// confirmed answer. A tap with nothing to agree to, or while a request is
    /// in flight, sends nothing and returns `nil`.
    @discardableResult
    public func agree() -> Task<Void, Never>? {
        guard isAsking else { return nil }
        switch conduct {
        case .notRequired:
            grant()
            return nil
        case .required(let request):
            conduct = .recording(request)
            return Task { await self.record(request) }
        case .checking, .recording, .failed:
            return nil
        }
    }

    /// Decline, or the sheet was swiped away without an answer: the held
    /// request is dropped and nothing is sent.
    public func decline() {
        guard isAsking else { return }
        pending = nil
        isAsking = false
    }

    /// Retry after an unknown status or an acceptance that did not land.
    public func retryConductCheck() async {
        guard isAsking, case .failed = conduct else { return }
        await checkConduct()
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

    // MARK: Conduct

    private func grant() {
        granted = granted ?? PairingConsent()
        isAsking = false
    }

    /// `GET /book/me/terms`. Every failure, a `404` included, is unknown.
    private func checkConduct() async {
        checkGeneration += 1
        let generation = checkGeneration
        conduct = .checking
        let outcome: PairingConductStatus
        do {
            outcome = Self.status(after: try await conductTerms.fetchStatus())
        } catch {
            outcome = .failed(Self.failure(error, fallback: .requestNotCompleted))
        }
        guard generation == checkGeneration, isAsking else { return }
        conduct = outcome
    }

    /// `POST /book/me/terms` with exactly the request the sheet showed.
    private func record(_ request: TermsAcceptanceBody) async {
        do {
            let status = try await conductTerms.accept(request)
            guard isAsking, conduct == .recording(request) else { return }
            if status.decision(for: [.conduct]) == .confirmed {
                grant()
            } else {
                // A 200 that still requires Conduct, or proves nothing, did not land.
                conduct = .failed(UserFacingError(category: .requestNotCompleted))
            }
        } catch {
            guard isAsking, conduct == .recording(request) else { return }
            if TermsAcceptanceBody.isVersionMismatch(error) {
                // The version shown is stale: show the current one and wait
                // for a new tap rather than agreeing on the reader's behalf.
                await checkConduct()
            } else {
                conduct = .failed(Self.failure(error, fallback: .serviceUnavailable))
            }
        }
    }

    private static func status(after status: TermsAcceptanceStatus) -> PairingConductStatus {
        switch status.decision(for: [.conduct]) {
        case .confirmed: .notRequired
        case .required(let request): .required(request)
        case .unknown: .failed(UserFacingError(category: .serviceUnavailable))
        }
    }

    private static func failure(_ error: any Error, fallback: UserFacingError.Category) -> UserFacingError {
        UserFacingError.mapping(error) ?? UserFacingError(category: fallback)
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
                conduct: gate.conduct,
                onConsent: { gate.agree() },
                onDecline: { gate.decline() },
                onRetryConduct: { Task { await gate.retryConductCheck() } }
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
    let conduct: PairingConductStatus
    let onConsent: () -> Void
    let onDecline: () -> Void
    let onRetryConduct: () -> Void

    @Environment(\.dismiss) private var dismiss

    /// - Parameters:
    ///   - conduct: the reader's Code of Conduct status from the gate. When it
    ///     is required, I Agree also records Conduct and the sheet stays until
    ///     the server confirms it; the gate then closes the sheet.
    public init(
        partnerDisplayName: String?,
        conduct: PairingConductStatus = .notRequired,
        onConsent: @escaping () -> Void,
        onDecline: @escaping () -> Void,
        onRetryConduct: @escaping () -> Void = {}
    ) {
        self.partnerDisplayName = partnerDisplayName
        self.conduct = conduct
        self.onConsent = onConsent
        self.onDecline = onDecline
        self.onRetryConduct = onRetryConduct
    }

    /// The Conduct acceptance line, its link resolved from ``ChapterFlowWebLinks``.
    static var conductAcceptanceText: AttributedString {
        ChapterFlowWebLinks.resolvingLegalLinks(in: AttributedString(localized: """
        Agreeing also records that you accept the [Code of Conduct](conduct).
        """))
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: .cfSpacing24) {
                    iconHeader
                    titleText
                    bulletList
                    conductNote
                    conductStatus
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
            // Sent to an active partner whatever the privacy settings say.
            bulletRow(icon: "person.crop.circle.fill", text: "See each other's name, reader level and badge count")
            // Both settings are off until the reader turns them on.
            bulletRow(icon: "chart.bar.fill", text: "Share your streak and progress, if you choose to")
            // The only cap is the server's: one nudge per partner per day
            // (`me/pairs/[partnerId]/nudge/route.ts:30-33`).
            bulletRow(icon: "bell.badge.fill", text: "Send and receive reading nudges (one nudge per partner per day)")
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

    /// The Conduct step: what I Agree also records, a check in flight, or an
    /// unknown status with Retry (never drawn as "not required").
    @ViewBuilder
    private var conductStatus: some View {
        switch conduct {
        case .notRequired:
            EmptyView()
        case .required, .recording:
            Text(Self.conductAcceptanceText)
                .font(.cf(.caption))
                .foregroundStyle(Color.cfLabel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("pairing-conduct-acceptance")
        case .checking:
            ProgressView()
                .accessibilityLabel("Checking your Code of Conduct agreement")
        case .failed(let error):
            CFInlineStateView(
                state: CFInlineState(
                    kind: error.category == .connection ? .offline : .error,
                    title: error.title,
                    message: error.message
                ),
                retryAction: CFInlineRetryAction("Try Again") { onRetryConduct() }
            )
        }
    }

    private var actionButtons: some View {
        VStack(spacing: .cfSpacing12) {
            Button {
                onConsent()
                // With Conduct to record, the gate closes the sheet once the
                // server confirms it; closing it here would read as Decline.
                if conduct == .notRequired { dismiss() }
            } label: {
                Text("I Agree — Pair Up")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, .cfSpacing12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!conduct.allowsAgreement)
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

#Preview("PairingConsentView — Conduct required") {
    PairingConsentView(
        partnerDisplayName: "Reading Partner",
        conduct: .required(TermsAcceptanceBody(version: "preview", documents: [.conduct])!),
        onConsent: {},
        onDecline: {}
    )
}

#Preview("PairingConsentView — Conduct unknown") {
    PairingConsentView(
        partnerDisplayName: "Reading Partner",
        conduct: .failed(UserFacingError(category: .connection)),
        onConsent: {},
        onDecline: {}
    )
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
