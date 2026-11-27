import SwiftUI
import CoreKit
import DesignSystem
import Networking
import Persistence

// MARK: - The first-run Terms and Conduct gate (NL-app-store-submission-09, OD-20)

/// What the first-run agreement shows, as model state.
///
/// The agreement is not an ``OnboardingStep``: those are the server's progress
/// vocabulary. It is a gate on the model's transitions — leaving `.welcome`,
/// every progress and completion write, Skip, and a resumed run — opened only by
/// a `200` from `GET` or `POST /book/me/terms` reporting both documents not
/// required (``TermsAcceptanceStatus/decision(for:)``).
enum OnboardingTermsGate: Equatable {
    /// Nothing asked yet: the welcome sequence is on screen.
    case idle
    /// `GET /book/me/terms` is in flight.
    case checking
    /// Acceptance is required; "I Agree" sends exactly this request.
    case awaitingAgreement(TermsAcceptanceBody)
    /// `POST /book/me/terms` is in flight with this request.
    case recording(TermsAcceptanceBody)
    /// The status is unknown or the acceptance did not land: Retry re-checks.
    case failed(UserFacingError)
    /// This account's acceptance is confirmed and durably recorded.
    case confirmed

    /// `true` while the agreement owns the screen.
    var holdsFlow: Bool {
        switch self {
        case .idle, .confirmed: false
        case .checking, .awaitingAgreement, .recording, .failed: true
        }
    }

    var isInFlight: Bool {
        switch self {
        case .checking, .recording: true
        case .idle, .awaitingAgreement, .failed, .confirmed: false
        }
    }
}

/// The action that met the gate, resumed once acceptance is confirmed.
enum OnboardingTermsGateAction: Equatable {
    case advance
    case skip
    case requestNotifications
    case retryCompletion
    /// A resumed run or a queued replay: nothing to repeat, the step shows.
    case resume
}

extension OnboardingModel {
    /// First run needs both documents.
    static let termsGateDocuments: Set<TermsDocument> = [.terms, .conduct]

    /// `true` when acceptance is confirmed, now or by the check this call makes.
    /// Otherwise the agreement holds the flow and `action` waits for it.
    func confirmTerms(before action: OnboardingTermsGateAction) async -> Bool {
        if termsGate == .confirmed { return true }
        if action != .resume || termsGatePendingAction == nil {
            termsGatePendingAction = action
        }
        switch termsGate {
        case .checking, .recording, .awaitingAgreement:
            // In flight, or already asking for a tap: nothing more is sent.
            return false
        case .idle, .failed, .confirmed:
            await checkTermsStatus()
        }
        guard termsGate == .confirmed else { return false }
        termsGatePendingAction = nil
        return true
    }

    /// "I Agree": one `POST` with the version on screen and exactly the
    /// documents the server still requires. A tap while a request is in flight,
    /// or with nothing to agree to, sends nothing.
    func agreeToTerms() async {
        guard case .awaitingAgreement(let request) = termsGate else { return }
        guard let ticket = try? workPermit.begin() else { return }
        termsGate = .recording(request)
        do {
            let status = try await repository.acceptTerms(request)
            applyTermsStatus(status, ticket: ticket, afterAgreement: true)
        } catch {
            guard (try? workPermit.validate(ticket)) != nil else { return }
            if error.isCancellation {
                termsGate = .awaitingAgreement(request)
                return
            } else if TermsAcceptanceBody.isVersionMismatch(error) {
                // The shown version is stale: show the current one and wait
                // for a new tap rather than agreeing on the reader's behalf.
                await checkTermsStatus()
            } else {
                termsGate = .failed(UserFacingError.mapping(error) ?? UserFacingError(category: .serviceUnavailable))
            }
        }
        if termsGate == .confirmed { await resumeAfterTermsConfirmed() }
    }

    /// Retry from an unknown or failed state: re-checks the status; a
    /// confirmation resumes the action that met the gate.
    func retryTermsCheck() async {
        guard case .failed = termsGate else { return }
        await checkTermsStatus()
        if termsGate == .confirmed { await resumeAfterTermsConfirmed() }
    }

    /// `GET /book/me/terms`. Every failure, a `404` included, is unknown.
    private func checkTermsStatus() async {
        guard let ticket = try? workPermit.begin() else { return }
        termsGate = .checking
        do {
            let status = try await repository.fetchTermsStatus()
            applyTermsStatus(status, ticket: ticket, afterAgreement: false)
        } catch {
            guard (try? workPermit.validate(ticket)) != nil else { return }
            // A cancelled check proved nothing either: it holds, with Retry.
            termsGate = .failed(UserFacingError.mapping(error) ?? UserFacingError(category: .requestNotCompleted))
        }
    }

    private func applyTermsStatus(_ status: TermsAcceptanceStatus, ticket: UInt64, afterAgreement: Bool) {
        guard (try? workPermit.validate(ticket)) != nil else { return }
        switch status.decision(for: Self.termsGateDocuments) {
        case .confirmed:
            // Recorded only while this session's permit is valid: an
            // acceptance that lands after sign-out is never written.
            try? workPermit.commit(ticket) {
                draftStore.recordConfirmedTermsAcceptance(version: status.currentTermsVersion)
                termsGate = .confirmed
            }
        case .required(let request):
            // A 200 to "I Agree" that still requires a document did not land.
            termsGate = afterAgreement
                ? .failed(UserFacingError(category: .requestNotCompleted))
                : .awaitingAgreement(request)
        case .unknown:
            termsGate = .failed(UserFacingError(category: .unexpectedResponse))
        }
    }

    private func resumeAfterTermsConfirmed() async {
        let action = termsGatePendingAction
        termsGatePendingAction = nil
        switch action {
        case .advance?: await advance()
        case .skip?: await skip()
        case .requestNotifications?: await requestNotificationsAndAdvance()
        case .retryCompletion?: await retryCompletion()
        case .resume?, nil: break
        }
    }
}

// MARK: - The agreement screen

/// The first-run agreement, after the value props and before interests.
///
/// Both documents are links, one sentence states the zero-tolerance rule, and
/// one affirmative control records the acceptance. Nothing is pre-selected and
/// there is no way to dismiss it: the flow continues only through "I Agree"
/// (or a server-proven onboarded account, which closes the flow instead).
struct TermsAgreementView: View {
    let model: OnboardingModel

    /// The agreement line, both links resolved from ``ChapterFlowWebLinks``.
    static var agreementText: AttributedString {
        ChapterFlowWebLinks.resolvingLegalLinks(in: AttributedString(localized: """
        To use ChapterFlow, read and agree to the [Terms of Service](terms) and the [Code of Conduct](conduct).
        """))
    }

    var body: some View {
        VStack(spacing: .cfSpacing16) {
            ScrollView {
                VStack(spacing: .cfSpacing24) {
                    Image(systemName: "hand.raised")
                        .font(.cf(.display))
                        .fontWeight(.light)
                        .foregroundStyle(Color.cfAccent)
                        .accessibilityHidden(true)

                    Text("Before You Begin")
                        .cfTextStyle(.titleXL)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)

                    Text(Self.agreementText)
                        .cfTextStyle(.body)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("ChapterFlow has zero tolerance for objectionable content and abusive users; you can report content and block other readers at any time.")
                        .cfTextStyle(.body)
                        .foregroundStyle(Color.cfContentSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, .cfSpacing32)
                .padding(.top, .cfSpacing64)
                .frame(maxWidth: .infinity)
            }

            actions
                .padding(.horizontal, .cfSpacing24)
                .padding(.bottom, .cfSpacing24)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("onboarding-terms-agreement")
    }

    // MARK: Actions

    private var canAgree: Bool {
        if case .awaitingAgreement = model.termsGate { return true }
        return false
    }

    private var failure: UserFacingError? {
        if case .failed(let error) = model.termsGate { return error }
        return nil
    }

    private var actions: some View {
        VStack(spacing: .cfSpacing12) {
            if let failure {
                CFInlineStateView(
                    state: CFInlineState(
                        kind: failure.category == .connection ? .offline : .error,
                        title: failure.title,
                        message: failure.message
                    ),
                    retryAction: CFInlineRetryAction("Try Again") {
                        Task { await model.retryTermsCheck() }
                    }
                )
            } else if model.termsGate.isInFlight {
                ProgressView()
                    .accessibilityLabel("Checking your agreement")
            }

            Button {
                Task { await model.agreeToTerms() }
            } label: {
                Text("I Agree").frame(maxWidth: .infinity)
            }
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .frame(minHeight: 44)
            .opacity(canAgree ? 1 : 0.4)
            .disabled(!canAgree)
            .accessibilityIdentifier("onboarding-terms-agree")
            .accessibilityLabel("I Agree")
            .accessibilityHint("Agrees to the Terms of Service and the Code of Conduct")
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Agreement — awaiting") {
    TermsAgreementPreview(gate: .awaitingAgreement(TermsAcceptanceBody(version: "preview", documents: [.terms, .conduct])!))
}

#Preview("Agreement — failed, AX5") {
    TermsAgreementPreview(gate: .failed(UserFacingError(category: .connection)))
        .dynamicTypeSize(.accessibility5)
}

/// Renders the agreement with a seeded gate state, over mock dependencies.
private struct TermsAgreementPreview: View {
    let gate: OnboardingTermsGate

    var body: some View {
        let defaults = UserDefaults(suiteName: "preview-onboarding-terms")!
        let model = OnboardingModel(
            preferences: AppPreferences(defaults: defaults),
            repository: MockOnboardingRepository(),
            goalStore: DailyGoalStore(defaults: defaults),
            draftStore: OnboardingDraftStore(store: KeyValueStore(defaults: defaults)),
            workPermit: SessionWorkPermit()
        )
        model.termsGate = gate
        return TermsAgreementView(model: model)
            .background(Color.cfBackground)
    }
}
#endif
