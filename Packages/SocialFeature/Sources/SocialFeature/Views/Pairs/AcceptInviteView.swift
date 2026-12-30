import SwiftUI
import DesignSystem
import CoreKit

/// Manual invite-code entry + acceptance screen.
///
/// **Critical**: iOS has no deferred deep linking, so a brand-new user who
/// follows the Universal Link through an App Store install loses the code.
/// This screen is the authoritative fallback — the user types or pastes the
/// code and taps "Accept".
///
/// It can also be shown pre-filled when the app receives the deep link while
/// already installed (the code is extracted from the URL and injected via
/// ``PairsView`` or ``ProfileView``'s deep-link sheet).
///
/// Every accept passes through ``PairingConsentView`` first (CL-033, OD-20):
/// no `POST /book/me/pairs/accept/{code}` is sent until the reader taps I Agree
/// in this presentation. The consent is held by this view's own gate, so it
/// lasts exactly as long as this presentation and is never stored.
public struct AcceptInviteView: View {

    private let model: PairsModel

    @State private var code: String
    /// Local presentation state for the two safety sheets.
    ///
    /// Deliberately not ``PairsModel/reportTarget`` / ``PairsModel/blockTarget``:
    /// those drive sheets owned by ``PairsView``, which is the view PRESENTING
    /// this one, and a presenter cannot raise a second sheet while this one is
    /// up. The actions still run through the same model methods, so the block
    /// and the report are the same work, filed the same way.
    @State private var isPresentingReport = false
    @State private var isPresentingBlock = false
    /// Whether THIS screen accepted the invite it is confirming.
    ///
    /// The model holds the accepted partner so blocking can clear it, and that
    /// outlives a swiped-away sheet — without this, re-opening Enter Invite Code
    /// would greet the user with a confirmation for an acceptance they finished
    /// with minutes ago.
    @State private var didAccept = false
    /// This presentation's pairing consent. A new presentation asks again.
    @State private var consent = PairingConsentGate()
    @Environment(\.dismiss) private var dismiss
    /// A report filed from the confirmation is settled by a drain this screen
    /// never observes, and it may well finish while the app is backgrounded, so
    /// every return to the foreground re-asks what became of it.
    @Environment(\.scenePhase) private var scenePhase

    public init(model: PairsModel, initialCode: String) {
        self.model = model
        _code = State(initialValue: initialCode)
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: .cfSpacing32) {
                safetyStrip
                headerSection
                codeEntrySection
                if let error = model.operationError {
                    errorBanner(error)
                }
                acceptButton
                manualHint
            }
            .padding(.horizontal, .cfSpacing24)
            .padding(.vertical, .cfSpacing32)
        }
        .background(Color.cfGroupedBackground)
        .navigationTitle("Accept Invite")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
        }
        .pairingConsent(consent)
        .sheet(isPresented: successSheetBinding) {
            successSheet
        }
        .task { await model.refreshSafetyState() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await model.refreshSafetyState() }
        }
    }

    /// What became of the safety work filed from this screen — on the screen it
    /// was filed from, in every state that screen can be in.
    ///
    /// Reporting the partner named by the confirmation does not un-pair them and
    /// does not close the confirmation, so the outcome has to be visible here
    /// rather than only inside a sheet the user has since dismissed — the rule
    /// ``PublicProfileView`` states and this screen did not keep. The
    /// confirmation sheet carries its own copy of the strip: a sheet covers this
    /// content, so an outcome that only lived behind it would be invisible for
    /// exactly as long as the sheet is up.
    ///
    /// No retry is offered for the FAILURE half here, and that is deliberate.
    /// Both of this screen's failable actions — block and report — are filed
    /// from a sheet that stays open on a refusal with its own control to try
    /// again, and once the confirmation is gone there is nobody a retry could be
    /// addressed to. The delivery banner's retry is a different thing and is
    /// offered: it re-arms a report the journal is still holding.
    @ViewBuilder
    private var safetyStrip: some View {
        let strip = SafetySurfaceStrip(
            error: model.safetyError,
            reportState: model.lastReportState,
            onRetryReport: { Task { await model.retryLastReport() } }
        )
        if !strip.isEmpty { strip }
    }

    /// The confirmation is on screen exactly while the model has somebody to
    /// confirm. Blocking that person clears it, so the sheet cannot outlive the
    /// name it was showing.
    private var successSheetBinding: Binding<Bool> {
        Binding(
            get: { didAccept && Self.hasAcceptToConfirm(model) },
            set: {
                if !$0 {
                    didAccept = false
                    model.dismissAcceptedPair()
                }
            }
        )
    }

    /// Whether the model holds an accept to confirm: a named partner, or an
    /// accepted invite whose partner the re-read could not name (invariant 10).
    /// Internal for tests.
    static func hasAcceptToConfirm(_ model: PairsModel) -> Bool {
        model.acceptedPair != nil || model.acceptedWithUnknownPartner
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: "person.2.badge.gearshape")
                .font(.system(size: 44))
                .foregroundStyle(Color.cfAccent)

            VStack(spacing: .cfSpacing8) {
                Text("Accept a Partner Invite")
                    .font(.cfTitle2)
                    .foregroundStyle(Color.cfLabel)
                    .multilineTextAlignment(.center)

                Text("Enter the invite code your reading partner shared with you.")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
        }
    }

    // MARK: - Code entry

    private var codeEntrySection: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Text("Invite Code")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)

            TextField("e.g. ABCD-1234", text: $code)
                .font(.cfBody.monospaced())
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                #endif
                .autocorrectionDisabled()
                .padding(.cfSpacing12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: .cfRadius12))
                .accessibilityLabel("Invite code text field")
                .onChange(of: code) { _, newValue in
                    if model.operationError != nil {
                        model.operationError = nil
                    }
                    code = newValue.uppercased()
                }
        }
    }

    // MARK: - Error banner

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: .cfSpacing12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.cfBody)
                .foregroundStyle(Color.cfLabel)
        }
        .padding(.cfSpacing16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: .cfRadius12))
        .accessibilityLabel("Error: \(message)")
    }

    // MARK: - Accept button

    private var acceptButton: some View {
        Button {
            Task {
                await consent.perform(conduct: PairingConductTerms(repository: model.profileRepository)) { granted in
                    await performAccept(consent: granted)
                }
            }
        } label: {
            HStack(spacing: .cfSpacing8) {
                if model.isAccepting {
                    ProgressView()
                        .scaleEffect(0.9)
                        .tint(.white)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                }
                Text(model.isAccepting ? "Accepting…" : "Accept Invite")
                    .font(.cfHeadline)
            }
            .frame(maxWidth: .infinity)
            .padding(.cfSpacing16)
            .background(
                isAcceptEnabled ? Color.cfAccent : Color.cfFill,
                in: RoundedRectangle(cornerRadius: .cfRadius12)
            )
            .foregroundStyle(isAcceptEnabled ? .white : Color.cfSecondaryLabel)
        }
        .disabled(!isAcceptEnabled)
        .accessibilityLabel("Accept reading partner invite")
    }

    private var isAcceptEnabled: Bool {
        !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.isAccepting
            // Not re-offered for a code the server refused as `blocked`.
            && model.offersAccept(code: code)
    }

    // MARK: - Manual hint

    private var manualHint: some View {
        VStack(spacing: .cfSpacing8) {
            Text("Don't have a code?")
                .font(.cfCaption)
                .foregroundStyle(Color.cfSecondaryLabel)
            Text("Ask your reading partner to send you their invite link or code.")
                .font(.cfCaption)
                .foregroundStyle(Color.cfTertiaryLabel)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: - Success sheet

    /// Who the confirmation's context-menu items name.
    ///
    /// The SUBJECT is built here so the affordance can be asserted without a
    /// rendered hierarchy — this sheet names a person the user has never met,
    /// and the remedy for that has to be provably on it. The LABELS are not:
    /// pre-building `"Block \(who)"` as `String` hands `Label(_:systemImage:)`
    /// its verbatim initialiser, so the copy reaches no catalog and the
    /// committed `Block %@` / `Report %@` keys go unused. Interpolating the
    /// subject inside the literal below keeps the pairs list's own keys — which
    /// is what "reuse the SAFE-02 machinery exactly" means for its strings too.
    static func safetyActionSubject(for pair: ReadingPair) -> String {
        pair.partnerDisplayName ?? "Partner"
    }

    private var successSheet: some View {
        VStack(spacing: .cfSpacing24) {
            Image(systemName: "person.2.fill")
                .font(.system(size: 60))
                .foregroundStyle(Color.cfAccent)

            VStack(spacing: .cfSpacing8) {
                if let pair = model.acceptedPair {
                    Text("You're Now Partners!")
                        .font(.cf(.title))
                        .foregroundStyle(Color.cfLabel)
                    partnerLine(pair)
                } else {
                    // Accepted, but the pairs list could not name the partner:
                    // say so and name nobody. The list reloads when it next
                    // appears.
                    Text("Invite Accepted")
                        .font(.cf(.title))
                        .foregroundStyle(Color.cfLabel)
                    Text("Your new reading partner will appear in Reading Partners.")
                        .font(.cf(.body))
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .multilineTextAlignment(.center)
                }
            }

            safetyStrip

            Button("Done") {
                didAccept = false
                model.dismissAcceptedPair()
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(.cfAccent)
        }
        .padding(.cfSpacing32)
        .presentationDetents([.medium])
        .sheet(isPresented: $isPresentingReport) { reportSheet }
        .sheet(isPresented: $isPresentingBlock) { blockSheet }
    }

    /// The sentence that names the new partner — and, on the same element, the
    /// two remedies for it. Same affordances as the pairs list row: a context
    /// menu for discovery and touch, and VoiceOver actions that reach them
    /// without one.
    private func partnerLine(_ pair: ReadingPair) -> some View {
        let who = Self.safetyActionSubject(for: pair)
        return Text(
            "You and \(pair.partnerDisplayName ?? "your partner") can each share your streak and progress from Privacy Settings in Profile."
        )
        .font(.cfBody)
        .foregroundStyle(Color.cfSecondaryLabel)
        .multilineTextAlignment(.center)
        .contextMenu {
            Button(role: .destructive) {
                isPresentingBlock = true
            } label: {
                Label("Block \(who)", systemImage: "hand.raised")
            }
            Button(role: .destructive) {
                isPresentingReport = true
            } label: {
                Label("Report \(who)", systemImage: "flag")
            }
        }
        .accessibilityActions {
            Button("Block") { isPresentingBlock = true }
            Button("Report") { isPresentingReport = true }
        }
    }

    /// Closes on a report that was written down and stays open, showing the
    /// error, on one that was not — ``ReportView`` dismisses itself only on
    /// Cancel, so a caller that never closes it would leave a filed report's
    /// sheet up and invite the user to file the same report twice.
    @ViewBuilder
    private var reportSheet: some View {
        if let pair = model.acceptedPair {
            ReportView(
                displayName: pair.partnerDisplayName,
                errorMessage: model.safetyError,
                onSubmit: { reason, details in
                    if await model.report(
                        partnerId: pair.partnerId, reason: reason, details: details
                    ) {
                        isPresentingReport = false
                    }
                },
                onCancel: { isPresentingReport = false; model.dismissSafetyError() }
            )
        }
    }

    /// The block sheet stays open on a block that was not written down and says
    /// so, rather than closing on an action that did not happen.
    @ViewBuilder
    private var blockSheet: some View {
        if let pair = model.acceptedPair {
            BlockConfirmationView(
                displayName: pair.partnerDisplayName,
                errorMessage: model.safetyError,
                isLoading: model.isSubmittingBlock,
                onBlock: {
                    Task {
                        if await model.block(
                            partnerId: pair.partnerId,
                            displayName: pair.partnerDisplayName
                        ) {
                            isPresentingBlock = false
                        }
                    }
                },
                onCancel: { isPresentingBlock = false; model.dismissSafetyError() }
            )
        }
    }

    // MARK: - Actions

    private func performAccept(consent granted: PairingConsent) async {
        do {
            _ = try await model.acceptInvite(code: code, consent: granted)
            didAccept = true
        } catch let appError as AppError {
            model.operationError = appError.errorDescription ?? appError.code
        } catch {
            model.operationError = error.localizedDescription
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("AcceptInviteView — empty") {
    NavigationStack {
        AcceptInviteView(
            model: PairsModel(repository: FakeSocialRepository.loaded),
            initialCode: ""
        )
    }
}

#Preview("AcceptInviteView — pre-filled (deep link)") {
    NavigationStack {
        AcceptInviteView(
            model: PairsModel(repository: FakeSocialRepository.loaded),
            initialCode: "ABCD-1234"
        )
    }
}

#Preview("AcceptInviteView — dark") {
    NavigationStack {
        AcceptInviteView(
            model: PairsModel(repository: FakeSocialRepository.loaded),
            initialCode: ""
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("AcceptInviteView — XXL text") {
    NavigationStack {
        AcceptInviteView(
            model: PairsModel(repository: FakeSocialRepository.loaded),
            initialCode: ""
        )
    }
    .dynamicTypeSize(.accessibility3)
}
#endif
