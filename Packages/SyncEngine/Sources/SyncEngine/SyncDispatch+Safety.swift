import Foundation
import Networking
import Persistence

// MARK: - Safety dispatch
//
// Extracted from `SyncDispatch.swift` to keep that file inside the 600-line
// budget. Same extension, same dispatcher — a block and a report are ordinary
// durable mutations and are drained by the one engine that drains everything
// else.

extension SyncEngine {

    /// Places or lifts a block.
    ///
    /// The block is already in force on this device from the moment the user
    /// asked — that is a filter the acting user owns, not a grant — but only the
    /// outcome recorded here tells the app whether the SERVER has it, which is
    /// what stops the block leaking away when the account is used elsewhere.
    func dispatchSafetyBlock(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: SafetyBlockPayload.self)
        guard !payload.userId.isEmpty else {
            return .quarantined(.missingRequiredField)
        }
        struct BlockAck: Decodable, Sendable {}
        let endpoint = payload.blocked
            ? try Endpoints.blockUser(userId: payload.userId)
            : Endpoints.unblockUser(userId: payload.userId)
        let _: BlockAck = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        return .applied
    }

    /// Submits one moderation report.
    ///
    /// A report with neither a target user nor a piece of content names nothing a
    /// moderator could act on; it is refused before transport rather than retried
    /// forever against a body the route rejects.
    func dispatchSafetyReport(
        _ snapshot: SyncMutationSnapshot
    ) async throws -> MutationDispatchOutcome {
        let payload = try decodeStoredPayload(snapshot, as: SafetyReportPayload.self)
        let hasTarget = !(payload.targetUserId ?? "").isEmpty || !(payload.contentId ?? "").isEmpty
        guard hasTarget, !payload.reason.isEmpty, !payload.reportKey.isEmpty else {
            return .quarantined(.missingRequiredField)
        }
        struct ReportAck: Decodable, Sendable {}
        let endpoint = try Endpoints.submitReport(
            targetUserId: payload.targetUserId,
            contentId: payload.contentId,
            contentType: payload.contentType,
            reason: payload.reason,
            details: payload.details
        )
        let _: ReportAck = try await apiClient.send(endpoint, idempotencyKey: snapshot.mutationId)
        return .applied
    }
}
