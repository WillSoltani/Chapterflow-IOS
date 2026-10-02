import Foundation
import CoreKit
import Models
import Networking
import UserNotifications
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "commitments")

// MARK: - CommitmentRepository

/// If-then commitments against the deployed routes, plus the local follow-up
/// reminder for a commitment the server confirmed.
///
/// Endpoints:
/// - `GET  /book/me/commitments` — the only read. A single commitment's detail
///   is derived from this list (``commitment(id:)``): the server has no item GET.
/// - `POST /book/me/commitments` — `{bookId, chapterNumber, ifThenPlan, followUpDays}`
///   with an `Idempotency-Key` per create attempt.
/// - `PATCH /book/me/commitments/{id}` — `{action:"complete", …}` or `{action:"skip"}`.
///
/// There is no offline queue (CL-109): a write that cannot reach the server
/// throws `.offline`, writes nothing locally and invents no `local-` commitment;
/// the caller keeps the user's draft.
public actor CommitmentRepository {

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

    /// One commitment's detail, derived from the list (never `GET …/{id}`).
    public func commitment(id: String, forceRefresh: Bool = false) async throws -> Commitment? {
        try await fetchCommitments(forceRefresh: forceRefresh).value.first { $0.id == id }
    }

    // MARK: - Create

    /// Creates a commitment and, once the server has confirmed it, schedules
    /// its local follow-up reminder.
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
            scheduleNotification(for: resp.commitment)
            return resp.commitment
        } catch let error as AppError {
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
            cancelNotification(id: commitmentId)
            return resp
        } catch let error as AppError {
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

    // MARK: - Local notification scheduling
    // Notifications are iOS/macOS app-bundle features and crash if called from a
    // test runner process that has no app bundle. Guard on canImport(UIKit) so the
    // actor still compiles and tests pass on macOS without a bundle.

    private func scheduleNotification(for commitment: Commitment) {
        #if canImport(UIKit)
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "Time for your commitment check-in"
        content.body = "\(commitment.plan) — how did it go?"
        content.sound = .default
        content.userInfo = ["commitmentId": commitment.id, "type": "commitment_followup"]

        var components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute],
            from: commitment.followUpDate
        )
        components.hour = components.hour ?? 9
        components.minute = components.minute ?? 0

        let trigger = UNCalendarNotificationTrigger(
            dateMatching: components,
            repeats: false
        )
        let request = UNNotificationRequest(
            identifier: notificationId(for: commitment.id),
            content: content,
            trigger: trigger
        )
        center.add(request) { error in
            if let error {
                log.warning("Failed to schedule commitment notification: \(error)")
            }
        }
        #endif
    }

    private func cancelNotification(id: String) {
        #if canImport(UIKit)
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [notificationId(for: id)])
        #endif
    }

    private func notificationId(for commitmentId: String) -> String {
        "commitment_followup_\(commitmentId)"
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
