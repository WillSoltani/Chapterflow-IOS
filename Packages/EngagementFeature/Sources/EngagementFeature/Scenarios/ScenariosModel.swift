import Foundation
import SwiftUI
import Models
import Networking
import CoreKit

// MARK: - ScenarioLoadState

public enum ScenarioLoadState {
    case idle
    case loading
    case loaded(ScenariosResponse)
    case error(String)
}

// MARK: - ScenarioSubmitState

/// The honest state of the last submit, for the compose screen.
public enum ScenarioSubmitState: Equatable, Sendable {
    case idle
    case submitting
    /// The server recorded it; `submission.status` is the server's.
    case accepted(UserScenario)
    /// The server answered 2xx but its body could not be read: submitted,
    /// details unavailable. The list is refetched.
    case acceptedDetailsUnavailable
    /// The send did not get an answer (offline or the connection dropped), or
    /// the server answered 503 `points_award_contended`, which it may send after
    /// saving the submission (V8-04): it may or may not have been submitted. The
    /// draft is kept; before it is sent again the chapter's submissions are re-read.
    case mayHaveBeenSubmitted
    /// The server refused it (its message), e.g. the daily limit or a bound.
    case refused(message: String)
    /// Any other failure; nothing is claimed submitted.
    case failed(message: String)
}

// MARK: - ScenarioSubmissionGate

/// What stands between a valid draft and its POST (V2-15): the account's
/// AI-processing consent (OD-09) and the reader's Code of Conduct acceptance
/// (OD-20). Kept apart from ``ScenarioSubmitState``, which reports only what a
/// send did: nothing in this enum was ever sent.
public enum ScenarioSubmissionGate: Equatable, Sendable {
    /// Not consulted since the last answer, or the reader said Not now.
    case idle
    /// No account namespace: consent can be neither read nor recorded, so
    /// nothing is sent and no Agree is offered.
    case accountUnavailable
    /// The AI-processing disclosure is up: Agree records consent and sends;
    /// Not now sends nothing.
    case needsAIConsent
    /// `GET /book/me/terms` is in flight.
    case checkingConduct
    /// The Code of Conduct must be accepted; I Agree sends exactly this request.
    case needsConduct(TermsAcceptanceBody)
    /// `POST /book/me/terms` is in flight with this request.
    case recordingConduct(TermsAcceptanceBody)
    /// The Conduct status is unknown or the acceptance did not land: Retry.
    case conductFailed(UserFacingError)
    /// Both gates are confirmed for this account; the send may go.
    case open
}

// MARK: - Community scenario reporting

/// What a community-scenario Report sends to `POST /book/moderation/reports`:
/// `contentType` is always `"community_scenario"` and `contentId` the row's `id`.
public struct CommunityScenarioReportTarget: Equatable, Sendable {
    public static let contentType = "community_scenario"

    public let contentType: String
    public let contentId: String
    public let title: String

    public init(scenario: CommunityScenario) {
        contentType = Self.contentType
        contentId = scenario.id
        title = scenario.title
    }
}

/// The shell-injected Report action for community scenarios (the app reuses
/// SocialFeature's report flow; EngagementFeature never imports it). Without
/// one, no community scenario is drawn: user content is never shown without a
/// working way to report it.
public typealias CommunityScenarioReportAction = @MainActor (CommunityScenarioReportTarget) -> Void

// MARK: - ScenariosModel

/// View model for the Scenarios hub and compose flow.
///
/// Owns the fetch, submit, and validation lifecycle. Status and points are
/// server-authoritative — this model never grants points locally, never
/// queues a submission and never retries one by itself.
@Observable
@MainActor
public final class ScenariosModel {

    // MARK: Dependencies

    private let repository: ScenarioRepository
    public let bookId: String
    public let chapterNumber: Int

    // MARK: State

    public private(set) var loadState: ScenarioLoadState = .idle
    public private(set) var submitState: ScenarioSubmitState = .idle
    /// The AI-consent and Code of Conduct gates in front of every send (V2-15).
    public private(set) var submissionGate: ScenarioSubmissionGate = .idle

    /// How fresh the loaded list is (invariant 15).
    public private(set) var freshness: EngagementFreshness?
    /// Set when a refresh after a successful load failed; the loaded list stays.
    public private(set) var refreshFailure: AppError?

    /// A send whose outcome was unknown: when it started, and the submissions
    /// the server had listed before it (`nil` when no list had been read).
    /// Kept from the FIRST unconfirmed send until a check or send is confirmed.
    private struct UnconfirmedSend {
        let startedAt: Date
        let priorSubmissionIds: Set<String>?
    }

    private var unconfirmedSend: UnconfirmedSend?

    /// Why the last send's outcome is unknown; it picks the text of
    /// ``ScenarioSubmitState/mayHaveBeenSubmitted`` (V8-04).
    private enum UnconfirmedCause {
        /// Offline, or the connection dropped: no answer arrived.
        case noAnswer
        /// 503 `points_award_contended` (``PointsAwardContention``).
        case pointsAwardContended
    }

    private var unconfirmedCause: UnconfirmedCause = .noAnswer

    public var isSubmitting: Bool { submitState == .submitting }

    /// The message to show for the last submit, if any.
    public var submitError: String? {
        switch submitState {
        case .mayHaveBeenSubmitted:
            switch unconfirmedCause {
            case .noAnswer:
                return "You're offline or the connection dropped, so this may or may not have been submitted. "
                    + "Your draft is kept. Refresh to check before sending it again."
            case .pointsAwardContended:
                return String(
                    localized: "We couldn't confirm your scenario was submitted. Check your scenarios before you send it again."
                )
            }
        case .refused(let message), .failed(let message):
            return message
        case .idle, .submitting, .accepted, .acceptedDetailsUnavailable:
            return nil
        }
    }

    // MARK: Compose form fields

    public var title: String = ""
    public var scenario: String = ""
    public var whatToDo: String = ""
    public var whyItMatters: String = ""
    public var selectedScope: ScenarioScope = .work

    // MARK: Init

    private let now: @Sendable () -> Date

    public convenience init(repository: ScenarioRepository, bookId: String, chapterNumber: Int) {
        self.init(repository: repository, bookId: bookId, chapterNumber: chapterNumber, now: { Date() })
    }

    init(repository: ScenarioRepository, bookId: String, chapterNumber: Int, now: @escaping @Sendable () -> Date) {
        self.repository = repository
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.now = now
    }

    // MARK: - Load

    public func load() {
        guard case .idle = loadState else { return }
        loadState = .loading
        Task {
            await fetchScenarios()
        }
    }

    public func refresh() async {
        await fetchScenarios(forceRefresh: true)
    }

    private func fetchScenarios(forceRefresh: Bool = false) async {
        do {
            let resp = try await repository.fetchScenarios(
                bookId: bookId,
                chapterNumber: chapterNumber,
                forceRefresh: forceRefresh
            )
            loadState = .loaded(resp.value)
            freshness = resp.freshness
            refreshFailure = nil
        } catch {
            let appError = error as? AppError
                ?? .server(code: "unknown", message: error.localizedDescription, requestId: nil)
            if case .loaded = loadState {
                refreshFailure = appError
            } else {
                loadState = .error(appError.errorDescription ?? error.localizedDescription)
            }
        }
    }

    // MARK: - Validation (the route's bounds, `ScenarioBounds`)

    /// Whether the compose form is inside the route's bounds.
    public var isFormValid: Bool {
        ScenarioBounds.fits(title, ScenarioBounds.title)
            && ScenarioBounds.fits(scenario, ScenarioBounds.scenario)
            && ScenarioBounds.fits(whatToDo, ScenarioBounds.whatToDo)
            && ScenarioBounds.fits(whyItMatters, ScenarioBounds.whyItMatters)
            && {
                switch selectedScope {
                case .unknown: return false
                default: return true
                }
            }()
    }

    public var titleCharCount: Int { ScenarioBounds.serverLength(title) }
    public var scenarioCharCount: Int { ScenarioBounds.serverLength(scenario) }
    public var whatToDoCharCount: Int { ScenarioBounds.serverLength(whatToDo) }
    public var whyItMattersCharCount: Int { ScenarioBounds.serverLength(whyItMatters) }

    public var isTitleOverLimit: Bool { titleCharCount > ScenarioBounds.title.upperBound }
    public var isScenarioOverLimit: Bool { scenarioCharCount > ScenarioBounds.scenario.upperBound }
    public var isWhatToDoOverLimit: Bool { whatToDoCharCount > ScenarioBounds.whatToDo.upperBound }
    public var isWhyItMattersOverLimit: Bool { whyItMattersCharCount > ScenarioBounds.whyItMatters.upperBound }

    public var hasAnyOverLimit: Bool {
        isTitleOverLimit || isScenarioOverLimit || isWhatToDoOverLimit || isWhyItMattersOverLimit
    }

    // MARK: - Submit

    /// Sends the composed scenario once and records what the server said.
    public func submitScenario() async {
        guard isFormValid, submitState != .submitting else { return }
        guard await openSubmissionGate() else { return }
        submitState = .submitting
        let body = ScenarioPostBody(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            scenario: scenario.trimmingCharacters(in: .whitespacesAndNewlines),
            whatToDo: whatToDo.trimmingCharacters(in: .whitespacesAndNewlines),
            whyItMatters: whyItMatters.trimmingCharacters(in: .whitespacesAndNewlines),
            scope: selectedScope.rawValue
        )
        // This send, or the earlier unconfirmed one it may repeat: the check
        // looks for a submission THAT send could have created.
        let attempt = unconfirmedSend ?? UnconfirmedSend(startedAt: now(), priorSubmissionIds: knownSubmissionIds)
        do {
            if let pending = unconfirmedSend {
                if let existing = try await repository.serverHasSubmission(
                    matching: body,
                    sentAt: pending.startedAt,
                    priorSubmissionIds: pending.priorSubmissionIds,
                    bookId: bookId,
                    chapterNumber: chapterNumber
                ) {
                    // The earlier send did arrive: do not spend another one.
                    unconfirmedSend = nil
                    finishAccepted(.accepted(existing))
                    await fetchScenarios(forceRefresh: true)
                    return
                }
                unconfirmedSend = nil
            }
            let result = try await repository.submitScenario(
                bookId: bookId, chapterNumber: chapterNumber, body: body
            )
            finishAccepted(result)
            await fetchScenarios(forceRefresh: true)
        } catch AppError.offline {
            unconfirmedSend = attempt
            unconfirmedCause = .noAnswer
            submitState = .mayHaveBeenSubmitted
        } catch let error where PointsAwardContention.matches(error) {
            // The route saves an auto-approved submission before the award that
            // answered this 503 (scenarios `route.ts:315-345`, backend 220cc8ae):
            // it may be on the server, so the next submit checks the list first.
            unconfirmedSend = attempt
            unconfirmedCause = .pointsAwardContended
            submitState = .mayHaveBeenSubmitted
        } catch let error as AppError {
            switch error {
            case .rateLimited, .invalidInput:
                submitState = .refused(message: error.errorDescription ?? "The server did not accept this scenario.")
            default:
                submitState = .failed(message: error.errorDescription ?? "Couldn't submit the scenario.")
            }
        } catch {
            submitState = .failed(message: "Couldn't submit the scenario.")
        }
    }

    private func finishAccepted(_ result: ScenarioSubmitResult) {
        switch result {
        case .accepted(let submission): submitState = .accepted(submission)
        case .acceptedDetailsUnavailable: submitState = .acceptedDetailsUnavailable
        }
        clearDraft()
    }

    // MARK: - Form helpers

    /// Clears the form and the last submit state (a new compose).
    public func resetForm() {
        clearDraft()
        submitState = .idle
    }

    private func clearDraft() {
        title = ""
        scenario = ""
        whatToDo = ""
        whyItMatters = ""
        selectedScope = .work
    }

    // MARK: - Derived accessors

    /// The ids of the submissions the server listed, or `nil` before a list
    /// has been read (unknown, not "none").
    private var knownSubmissionIds: Set<String>? {
        guard case .loaded(let resp) = loadState else { return nil }
        return Set(resp.scenarios.map(\.id))
    }

    public var myScenarios: [UserScenario] {
        guard case .loaded(let resp) = loadState else { return [] }
        return resp.scenarios
    }

    public var communityScenarios: [CommunityScenario] {
        guard case .loaded(let resp) = loadState else { return [] }
        return resp.community
    }

    /// The community rows to draw with their report targets — `nil` (no
    /// community section at all) when the shell injected no report action.
    public func communityRows(reportAction: CommunityScenarioReportAction?) -> [CommunityScenarioReportTarget]? {
        guard reportAction != nil else { return nil }
        return communityScenarios.map(CommunityScenarioReportTarget.init(scenario:))
    }
}

// MARK: - Submission gates (V2-15: OD-09 AI consent, OD-20 Code of Conduct)

extension ScenariosModel {
    /// `true` only when this account has agreed to AI processing and the
    /// server confirmed its Code of Conduct. Otherwise ``submissionGate`` says
    /// what is needed and nothing is sent. A missing namespace is unknown.
    func openSubmissionGate() async -> Bool {
        guard repository.consentNamespace?.isEmpty == false else {
            submissionGate = .accountUnavailable
            return false
        }
        guard repository.isAIProcessingConsentGranted else {
            submissionGate = .needsAIConsent
            return false
        }
        switch submissionGate {
        case .checkingConduct, .recordingConduct:
            return false
        case .idle, .accountUnavailable, .needsAIConsent, .needsConduct, .conductFailed, .open:
            break
        }
        submissionGate = .checkingConduct
        do {
            apply(try await repository.conductDecision())
        } catch {
            submissionGate = .conductFailed(Self.gateFailure(error, fallback: .requestNotCompleted))
        }
        return submissionGate == .open
    }

    /// Agree on the AI-processing disclosure: records this account's consent,
    /// then continues the submission that met the gate.
    public func agreeToAIProcessing() async {
        guard submissionGate == .needsAIConsent else { return }
        guard repository.grantAIProcessingConsent() else {
            submissionGate = .accountUnavailable
            return
        }
        submissionGate = .idle
        await submitScenario()
    }

    /// Not now on the disclosure: nothing is recorded or sent; the draft stays.
    public func declineAIProcessing() {
        guard submissionGate == .needsAIConsent else { return }
        submissionGate = .idle
    }

    /// I Agree on the Code of Conduct step: one `POST /book/me/terms` naming
    /// only Conduct at the version shown. The submission continues only after a
    /// `200` that confirms it; a `409` shows the current version and waits.
    public func agreeToConduct() async {
        guard case .needsConduct(let request) = submissionGate else { return }
        submissionGate = .recordingConduct(request)
        do {
            switch try await repository.acceptConduct(request) {
            case .confirmed:
                submissionGate = .idle
                await submitScenario()
            case .required, .unknown:
                submissionGate = .conductFailed(UserFacingError(category: .requestNotCompleted))
            }
        } catch {
            if TermsAcceptanceBody.isVersionMismatch(error) {
                submissionGate = .idle
                _ = await openSubmissionGate()
            } else {
                submissionGate = .conductFailed(Self.gateFailure(error, fallback: .serviceUnavailable))
            }
        }
    }

    /// Not now on the Code of Conduct step: nothing is sent; the draft stays.
    public func declineConduct() {
        guard case .needsConduct = submissionGate else { return }
        submissionGate = .idle
    }

    /// Retry after an unknown Conduct status: re-checks, and continues the
    /// submission once it is confirmed.
    public func retrySubmissionGate() async {
        guard case .conductFailed = submissionGate else { return }
        submissionGate = .idle
        await submitScenario()
    }

    private func apply(_ decision: TermsAcceptanceDecision) {
        switch decision {
        case .confirmed: submissionGate = .open
        case .required(let request): submissionGate = .needsConduct(request)
        case .unknown: submissionGate = .conductFailed(UserFacingError(category: .serviceUnavailable))
        }
    }

    private static func gateFailure(_ error: any Error, fallback: UserFacingError.Category) -> UserFacingError {
        UserFacingError.mapping(error) ?? UserFacingError(category: fallback)
    }
}
