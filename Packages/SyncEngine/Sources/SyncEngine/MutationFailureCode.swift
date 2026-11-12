import CoreKit
import Foundation

enum MutationFailureCode: String, Sendable, Equatable {
    case authentication = "sync.failure.authentication"
    case verifierUnavailable = "sync.failure.verifier_unavailable"
    case rateLimited = "sync.failure.rate_limited"
    case forbidden = "sync.failure.forbidden"
    case offline = "sync.failure.offline"
    case invalidInput = "sync.failure.invalid_input"
    case notFound = "sync.failure.not_found"
    case server = "sync.failure.server"
    case responseDecoding = "sync.failure.response_decoding"
    /// The sign-in saved on this device could not produce a token (DEGRADED).
    case localAuthUnavailable = "sync.failure.local_auth_unavailable"
    /// One row's dispatch outlived ``SyncEngine/snapshotDispatchDeadline`` (CLAMP).
    case deadlineExceeded = "sync.failure.deadline_exceeded"
    /// The server is still working on this request (409, CL-073). The row spends
    /// no attempt; the code exists so the status can say what the pass met.
    case idempotencyInProgress = "sync.failure.idempotency_in_progress"
    case unknown = "sync.failure.unknown"

    init(error: Error) {
        if error is SnapshotDispatchDeadlineExceeded {
            self = .deadlineExceeded
            return
        }
        guard let appError = error as? AppError else {
            self = .unknown
            return
        }
        switch appError {
        case .unauthenticated, .reauthRequired:
            self = .authentication
        case .verifierUnavailable:
            self = .verifierUnavailable
        case .rateLimited:
            self = .rateLimited
        case .forbidden:
            self = .forbidden
        case .offline:
            self = .offline
        case .invalidInput:
            self = .invalidInput
        case .notFound:
            self = .notFound
        case .server(_, _, _, .forbidden?):
            // A typed 403 (`chapter_locked`, …) was `.forbidden` before W2-AI-ASK.
            self = .forbidden
        case .server where appError.isLocalAuthUnavailable:
            self = .localAuthUnavailable
        case .server where appError.isIdempotencyInProgress:
            self = .idempotencyInProgress
        case .server:
            self = .server
        case .decoding:
            self = .responseDecoding
        }
    }
}

extension MutationFailureCode {
    /// Whether this failure says nothing about the row: the next row would meet
    /// it too, so a pass stops walking (``SyncEngine/passWideFailureLimit``).
    var isPassWide: Bool {
        switch self {
        case .offline, .deadlineExceeded, .rateLimited:
            return true
        case .authentication, .verifierUnavailable, .forbidden, .invalidInput, .notFound,
             .server, .responseDecoding, .localAuthUnavailable, .idempotencyInProgress, .unknown:
            return false
        }
    }
}

extension AppError {
    /// The server's answer to a concurrent duplicate: 409 with this code (backend
    /// `app/app/api/book/_lib/idempotency-core.ts`, on every route wrapped in
    /// `runIdempotent`). Recognised here, by code, on any route.
    var isIdempotencyInProgress: Bool {
        guard case let .server(code, _, _, _) = self else { return false }
        return code == "idempotency_in_progress"
    }
}
