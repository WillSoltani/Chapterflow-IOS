import Foundation
import CoreKit
import Models
import Networking
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "commitments")

// MARK: - CommitmentRepository

/// If-then commitments against the deployed routes.
///
/// It schedules no notification. A confirmed create or follow-up, and a
/// follow-up the server may have saved (an unreadable 2xx, or 503
/// `points_award_contended`), is announced (``didChangeNotification``) and the
/// session's local-reminder owner (`SessionNotifications`) reschedules every
/// commitment follow-up from the server's list (CL-041, invariant 16, V8-05).
///
/// Endpoints:
/// - `GET  /book/me/commitments` — the only read. A single commitment's detail
///   is derived from this list: the server has no item GET.
/// - `POST /book/me/commitments` — `{bookId, chapterNumber, ifThenPlan, followUpDays}`
///   with an `Idempotency-Key` per create attempt.
/// - `PATCH /book/me/commitments/{id}` — `{action:"complete", …}` or `{action:"skip"}`.
///
/// There is no offline queue (CL-109): a write that cannot reach the server
/// throws `.offline`, writes nothing locally and invents no `local-` commitment;
/// the caller keeps the user's draft.
public actor CommitmentRepository {

    /// Posted (object: the repository) after the server confirmed a create or
    /// a follow-up. Carries nothing account-specific: a listener re-reads its
    /// own account's list.
    public static let didChangeNotification = Notification.Name("com.chapterflow.commitments.didChange")

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol

    // MARK: In-memory cache

    private var memCommitments: [Commitment]?
    /// When the server answered the list read that ``memCommitments`` holds;
    /// `nil` when no list read has been answered (a list holding only a
    /// just-created commitment is not the server's list and is never served).
    private var memFetchedAt: Date?

    // MARK: Init

    public init(apiClient: some APIClientProtocol) {
        self.apiClient = apiClient
    }

    // MARK: - Fetch all commitments

    /// The user's commitments as the server last listed them, with how fresh
    /// they are (invariant 15). A cache hit or an offline fallback is
    /// `isFromCache` with the time the server answered, never re-stamped;
    /// offline with no answered list, `.offline` is thrown.
    public func fetchCommitments(forceRefresh: Bool = false) async throws -> EngagementRead<[Commitment]> {
        if !forceRefresh, let cached = memCommitments, let fetchedAt = memFetchedAt {
            return EngagementRead(value: cached, fetchedAt: fetchedAt, isFromCache: true)
        }
        do {
            let resp: CommitmentsResponse = try await apiClient.send(Endpoints.getCommitments())
            let answeredAt = Date()
            memCommitments = resp.commitments
            memFetchedAt = answeredAt
            return EngagementRead(value: resp.commitments, fetchedAt: answeredAt, isFromCache: false)
        } catch AppError.offline {
            if let cached = memCommitments, let fetchedAt = memFetchedAt {
                return EngagementRead(value: cached, fetchedAt: fetchedAt, isFromCache: true)
            }
            throw AppError.offline
        }
    }

    // MARK: - Create

    /// Creates a commitment and, once the server has confirmed it, announces
    /// the change (``didChangeNotification``).
    ///
    /// - Parameter idempotencyKey: the attempt's key; the caller reuses it only
    ///   when retrying the same attempt.
    /// - Throws: `.offline` (nothing saved), ``CommitmentWriteRefusal`` for the
    ///   route's own refusals, or the client's error.
    public func createCommitment(
        bookId: String,
        chapterNumber: Int,
        ifThenPlan: String,
        followUpDays: Int,
        idempotencyKey: String
    ) async throws -> Commitment {
        let endpoint = try Endpoints.createCommitment(
            bookId: bookId, chapterNumber: chapterNumber, ifThenPlan: ifThenPlan, followUpDays: followUpDays
        )
        do {
            let resp: CommitmentResponse = try await apiClient.send(endpoint, idempotencyKey: idempotencyKey)
            upsertMemory(resp.commitment)
            announceChange()
            return resp.commitment
        } catch let error as AppError {
            // A 2xx whose body did not decode: the server saved it (V2-10). Drop
            // the cached list so the next read is the server's, and announce it.
            if case .decoding = error {
                invalidate()
                announceChange()
            }
            if let refusal = CommitmentWriteRefusal.classify(error) { throw refusal }
            throw error
        }
    }

    // MARK: - Follow-up (PATCH)

    /// Completes (with a reflection) or skips a commitment at follow-up time.
    /// The status shown afterwards is the server's.
    public func followUp(
        commitmentId: String,
        action: CommitmentFollowUpAction,
        reflection: String? = nil,
        outcome: CommitmentOutcome? = nil
    ) async throws -> CommitmentResponse {
        let endpoint = try Endpoints.updateCommitment(
            id: commitmentId,
            reflection: action == .complete ? reflection : nil,
            outcomeRawValue: action == .complete ? outcome?.rawValue : nil,
            action: action
        )
        do {
            let resp: CommitmentResponse = try await apiClient.send(endpoint)
            upsertMemory(resp.commitment)
            announceChange()
            return resp
        } catch let error as AppError {
            // A 2xx whose body did not decode: the server saved it (V2-10). A 503
            // `points_award_contended`: the server wrote `completed` before the
            // award that failed (`[commitmentId]/route.ts:108-135`, V8-05). Either
            // way the cached list may be stale: drop it so the next read is the
            // server's, and announce it. Nothing is sent again.
            if case .decoding = error {
                invalidate()
                announceChange()
            } else if PointsAwardContention.matches(error) {
                invalidate()
                announceChange()
            }
            if let refusal = CommitmentWriteRefusal.classify(error) { throw refusal }
            throw error
        }
    }

    // MARK: - Accessors

    public var commitments: [Commitment]? { memCommitments }

    public var activeCommitments: [Commitment] {
        (memCommitments ?? []).filter { $0.status == .active }
    }

    public func invalidate() {
        memCommitments = nil
        memFetchedAt = nil
    }

    // MARK: - Change announcement

    private func announceChange() {
        log.info("Commitments changed on the server; announcing for the reminder owner")
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    // MARK: - Memory helpers

    private func upsertMemory(_ commitment: Commitment) {
        var list = memCommitments ?? []
        if let idx = list.firstIndex(where: { $0.id == commitment.id }) {
            list[idx] = commitment
        } else {
            list.insert(commitment, at: 0)
        }
        memCommitments = list
    }
}

// MARK: - CommitmentWriteRefusal

/// The commitment routes' own refusals, named by the one helper that reads
/// their codes (`me/commitments/route.ts:32-41`, `[commitmentId]/route.ts:36-169`).
/// A 400 `invalid_*` reaches the client as `.invalidInput` (`ErrorEnvelope.swift`).
public enum CommitmentWriteRefusal: Error, Equatable, Sendable {
    /// 409 `commitment_exists`: this chapter already has an active commitment.
    case alreadyExists
    /// 409 `already_updated` / 400 `not_active`: the follow-up already happened.
    case alreadyUpdated
    /// 404 `not_found` on a follow-up.
    case notFound
    /// 400 `invalid_*` / `missing_book_id`: the server refused the input.
    case invalid(message: String)

    public static func classify(_ error: AppError) -> CommitmentWriteRefusal? {
        switch error {
        case .invalidInput(let message, _):
            return .invalid(message: message)
        case .notFound:
            return .notFound
        case .server(let code, let message, _, _):
            switch code {
            case "commitment_exists": return .alreadyExists
            case "already_updated", "not_active": return .alreadyUpdated
            case "missing_book_id": return .invalid(message: message)
            default: return nil
            }
        default:
            return nil
        }
    }

    public var message: String {
        switch self {
        case .alreadyExists: return "You already have an active commitment for this chapter."
        case .alreadyUpdated: return "This commitment was already updated."
        case .notFound: return "This commitment no longer exists."
        case .invalid(let message): return message
        }
    }
}
