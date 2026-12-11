import Foundation
import Observation
import CoreKit
import Models
import Networking

// MARK: - CommitmentDraft

/// What the create form holds for one chapter. It reaches the wire as
/// `ifThenPlan` by ``CommitmentPlan``'s one composition rule.
public struct CommitmentDraft: Equatable, Sendable {
    public let bookId: String
    public let chapterNumber: Int
    public var trigger: String
    public var action: String
    public var followUpDays: Int

    public init(bookId: String, chapterNumber: Int, trigger: String = "", action: String = "", followUpDays: Int = 7) {
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.trigger = trigger
        self.action = action
        self.followUpDays = followUpDays
    }

    /// The plan exactly as it will be sent.
    public var plan: CommitmentPlan { CommitmentPlan(trigger: trigger, action: action) }

    /// Both parts written, the composed plan inside the route's bounds, and a
    /// real chapter. Over-length is refused here, never truncated.
    public var isSendable: Bool {
        !trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && plan.check == .ok
            && chapterNumber >= 1
            && CommitmentPlan.followUpChoices.contains(followUpDays)
    }
}

extension CommitmentPlan {
    /// The route's follow-up choices (`route.ts:30`).
    static let followUpChoices = [3, 7]
}

// MARK: - CommitmentWriteResult

/// The honest result of a commitment write, for the form to show.
public enum CommitmentWriteResult: Equatable, Sendable {
    /// The server confirmed the write; the commitment is the server's.
    case saved(Commitment)
    /// Nothing reached the server: "not saved — you're offline". Keep the draft.
    case notSavedOffline
    /// The route refused (its code's own meaning).
    case refused(CommitmentWriteRefusal)
    /// The server answered 2xx but its body could not be read: saved, details
    /// unreadable (V2-10). No retry key is kept and the list is re-read, so the
    /// commitment shown is the server's.
    case savedDetailsUnreadable
    /// A follow-up answered 503 `points_award_contended` and a fresh read of
    /// the server's list shows it completed: saved, but its Insight Points were
    /// not added (V8-05). The commitment is the server's, from that read.
    case savedPointsNotAdded(Commitment)
    /// A follow-up answered 503 `points_award_contended` and no fresh read of
    /// the server's list could say whether it was saved (V8-05). Never "Not
    /// saved": the server writes the follow-up before the award.
    case followUpUnconfirmed
    /// Any other failure; nothing is claimed saved.
    case failed(message: String)
}

/// The result of the last commitment create, with the chapter it was for, so
/// a surface that launched the create can say what happened once it closes.
public struct CommitmentCreateReceipt: Equatable, Sendable {
    public let bookId: String
    public let chapterNumber: Int
    public let result: CommitmentWriteResult
}

// MARK: - CommitmentsModel

@Observable
@MainActor
public final class CommitmentsModel {

    // MARK: Load state

    public enum LoadState {
        case idle
        case loading
        case loaded([Commitment])
        case error(AppError)
    }

    // MARK: State

    public internal(set) var loadState: LoadState = .idle
    public private(set) var isCreating: Bool = false
    public private(set) var isSubmittingReflection: Bool = false
    /// How fresh the loaded list is (invariant 15).
    public private(set) var freshness: EngagementFreshness?
    /// Set when a refresh after a successful load failed; the loaded list stays.
    public private(set) var refreshFailure: AppError?
    /// The last create that was sent, and what it came to (V2-10); `nil` until one is.
    public private(set) var lastCreateResult: CommitmentCreateReceipt?

    // MARK: Dependencies

    private let repository: CommitmentRepository

    /// The last create attempt that did not get a confirmed answer. Its key is
    /// reused only when exactly that draft is sent again (a retry of the same
    /// attempt); any edit starts a new attempt with a new key.
    private var unconfirmedAttempt: (draft: CommitmentDraft, key: String)?
    private let makeKey: @Sendable () -> String

    // MARK: Init

    public init(repository: CommitmentRepository) {
        self.repository = repository
        self.makeKey = { UUID().uuidString }
    }

    init(repository: CommitmentRepository, makeKey: @escaping @Sendable () -> String) {
        self.repository = repository
        self.makeKey = makeKey
    }

    // MARK: - Load

    public func load() {
        guard case .idle = loadState else { return }
        Task { await fetchCommitments() }
    }

    public func refresh() async {
        await fetchCommitments(forceRefresh: true)
    }

    // MARK: - Create

    /// Sends `draft` once. The list is re-read from the server afterwards.
    public func create(_ draft: CommitmentDraft) async -> CommitmentWriteResult {
        guard draft.isSendable else {
            return .failed(message: "Write both parts of the plan, 10 to 500 characters in all.")
        }
        let result = await send(draft)
        lastCreateResult = CommitmentCreateReceipt(bookId: draft.bookId, chapterNumber: draft.chapterNumber, result: result)
        return result
    }

    private func send(_ draft: CommitmentDraft) async -> CommitmentWriteResult {
        isCreating = true
        defer { isCreating = false }
        let key: String
        if let attempt = unconfirmedAttempt, attempt.draft == draft {
            key = attempt.key
        } else {
            key = makeKey()
        }
        do {
            let commitment = try await repository.createCommitment(
                bookId: draft.bookId,
                chapterNumber: draft.chapterNumber,
                ifThenPlan: draft.plan.text,
                followUpDays: draft.followUpDays,
                idempotencyKey: key
            )
            unconfirmedAttempt = nil
            await fetchCommitments(forceRefresh: true)
            return .saved(commitment)
        } catch let refusal as CommitmentWriteRefusal {
            unconfirmedAttempt = nil
            if refusal == .alreadyExists { await fetchCommitments(forceRefresh: true) }
            return .refused(refusal)
        } catch AppError.offline {
            unconfirmedAttempt = (draft, key)
            return .notSavedOffline
        } catch AppError.decoding {
            // A 2xx whose body did not decode: the server saved it. Not "Not
            // saved", and no retry key: a resend would be a second commitment.
            unconfirmedAttempt = nil
            await fetchCommitments(forceRefresh: true)
            return .savedDetailsUnreadable
        } catch {
            // The outcome is unknown: a retry of this same draft reuses the key.
            unconfirmedAttempt = (draft, key)
            return .failed(message: (error as? AppError)?.errorDescription ?? "Couldn't save the commitment.")
        }
    }

    // MARK: - Follow-up

    /// Completes (`reflection`, optional `outcome`) or skips a commitment.
    public func followUp(
        commitmentId: String,
        action: CommitmentFollowUpAction,
        reflection: String? = nil,
        outcome: CommitmentOutcome? = nil
    ) async -> CommitmentWriteResult {
        isSubmittingReflection = true
        defer { isSubmittingReflection = false }
        do {
            let response = try await repository.followUp(
                commitmentId: commitmentId, action: action, reflection: reflection, outcome: outcome
            )
            await fetchCommitments(forceRefresh: true)
            return .saved(response.commitment)
        } catch let refusal as CommitmentWriteRefusal {
            await fetchCommitments(forceRefresh: true)
            return .refused(refusal)
        } catch AppError.offline {
            return .notSavedOffline
        } catch AppError.decoding {
            // A 2xx whose body did not decode: the follow-up was saved.
            await fetchCommitments(forceRefresh: true)
            return .savedDetailsUnreadable
        } catch let error where PointsAwardContention.matches(error) {
            return await contendedFollowUpResult(commitmentId: commitmentId, action: action)
        } catch {
            return .failed(message: (error as? AppError)?.errorDescription ?? "Couldn't save your follow-up.")
        }
    }

    /// The follow-up PATCH answered 503 `points_award_contended` (V8-05). The
    /// route writes `completed` before the award that failed
    /// (`me/commitments/[commitmentId]/route.ts:108-135`, backend 220cc8ae), so
    /// whether it was saved is decided from a FRESH read of the server's list
    /// only: never the cached list, and a failed read is unconfirmed. Nothing
    /// is sent again; a second PATCH would only answer 400 `not_active`.
    private func contendedFollowUpResult(
        commitmentId: String,
        action: CommitmentFollowUpAction
    ) async -> CommitmentWriteResult {
        guard let read = await fetchCommitments(forceRefresh: true), !read.isFromCache,
              let row = read.value.first(where: { $0.id == commitmentId }) else {
            return .followUpUnconfirmed
        }
        switch row.status {
        case .active:
            // The server still lists it active: this follow-up did not land.
            return .failed(message: String(localized: "Couldn't save your follow-up."))
        case .done:
            return action == .complete ? .savedPointsNotAdded(row) : .followUpUnconfirmed
        case .skipped:
            // A skip awards nothing, so no points were missed.
            return action == .skip ? .saved(row) : .followUpUnconfirmed
        case .expired, .unknown:
            // Closed some other way, or a status this client does not know:
            // the read cannot say that THIS follow-up was saved.
            return .followUpUnconfirmed
        }
    }

    // MARK: - Accessors

    public var activeCommitments: [Commitment] {
        guard case .loaded(let all) = loadState else { return [] }
        return all.filter { $0.status == .active }
    }

    /// Every commitment that is not active (completed, skipped, expired, or a
    /// status this client does not know), each shown with its own status.
    public var pastCommitments: [Commitment] {
        guard case .loaded(let all) = loadState else { return [] }
        return all.filter { $0.status != .active }
    }

    /// Commitments whose follow-up date has passed and are still active.
    public var overdueCommitments: [Commitment] {
        let now = Date()
        return activeCommitments.filter { $0.followUpDate <= now }
    }

    /// The active commitment for a chapter, if the server lists one.
    public func activeCommitment(bookId: String, chapterNumber: Int) -> Commitment? {
        activeCommitments.first { $0.bookId == bookId && $0.chapterNumber == chapterNumber }
    }

    // MARK: - Private

    /// Reads the list into ``loadState``; returns the read, or `nil` when it failed.
    @discardableResult
    private func fetchCommitments(forceRefresh: Bool = false) async -> EngagementRead<[Commitment]>? {
        if !forceRefresh, case .idle = loadState {
            loadState = .loading
        }
        do {
            let read = try await repository.fetchCommitments(forceRefresh: forceRefresh)
            loadState = .loaded(read.value)
            freshness = read.freshness
            refreshFailure = nil
            return read
        } catch {
            let appError = error as? AppError
                ?? .server(code: "unknown", message: error.localizedDescription, requestId: nil)
            if case .loaded = loadState {
                refreshFailure = appError
            } else {
                loadState = .error(appError)
            }
            return nil
        }
    }
}
