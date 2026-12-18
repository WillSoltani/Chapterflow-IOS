import CoreKit

// MARK: - PointsAwardContention

/// The shared points award helper's 503 (V8-04, V8-05).
///
/// After four attempts the award answers 503 `points_award_contended`
/// (backend `_lib/flow-points-award-core.ts:9`, `:42-48`). A route that calls
/// it may already have saved the user's work: the scenario POST writes the
/// submission before the award on its auto-approved path, and the commitment
/// PATCH writes `completed` before it. So this one code means "it may have been
/// saved", never "not saved", and the caller checks the server before anything
/// is sent again. The points are not granted later by anything.
///
/// It reaches the client as `.server(code:message:requestId:refusal: nil)`
/// (`ErrorEnvelope.swift`, the default arm). Every other failure — 503
/// `throttled`, `service_busy`, any other 5xx, a typed refusal — is not this.
enum PointsAwardContention {

    /// The award helper's code.
    static let code = "points_award_contended"

    /// `true` only for code ``code`` with no typed refusal.
    static func matches(_ error: any Error) -> Bool {
        guard case .server(let serverCode, _, _, .none)? = error as? AppError else { return false }
        return serverCode == code
    }
}
