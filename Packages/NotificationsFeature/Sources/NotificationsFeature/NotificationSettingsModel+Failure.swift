import CoreKit
import Foundation

extension NotificationSettingsModel {
    // MARK: - Error classification

    /// 400 `invalid_notification_prefs` / `invalid_settings_key` (and any other
    /// 400 `invalid_*`, which Networking maps to ``AppError/invalidInput(_:envelope:)``),
    /// 413 `payload_too_large`, and any other server refusal: the server would
    /// answer the same body the same way (`settings-patch-core.ts:98-99,167-172`,
    /// `http-guards-core.ts:185-248`). Everything else (offline, timeout, 5xx,
    /// 409 `settings_write_conflict`, 401, rate limit) is transient.
    static func isPermanentRejection(_ error: any Error) -> Bool {
        guard let appError = error as? AppError else { return false }
        switch appError {
        case .invalidInput:
            return true
        case .server(let code, _, _, let refusal):
            return code == "payload_too_large" || refusal != nil
        case .unauthenticated, .reauthRequired, .verifierUnavailable, .rateLimited,
             .forbidden, .offline, .notFound, .decoding:
            return false
        }
    }

    static func failure(from error: any Error) -> Failure {
        if let appError = error as? AppError {
            let code = appError.serverEnvelope?.code ?? appError.code
            return Failure(code: code, message: appError.errorDescription ?? appError.code)
        }
        return Failure(
            code: "transport",
            message: String(localized: "ChapterFlow couldn't reach the server.")
        )
    }
}
