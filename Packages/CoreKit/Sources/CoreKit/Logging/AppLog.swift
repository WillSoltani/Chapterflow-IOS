import Foundation
import os

/// A thin, privacy-aware wrapper over `os.Logger`.
///
/// Use one `AppLog` per subsystem area (`Category`).
///
/// **Why every message is redacted (WP-OBS-02).** `os.Logger` string
/// interpolation defaults a `String` value to `.private`, so a raw
/// `Logger` redacts an interpolated identifier in release builds on its own.
/// `AppLog` cannot inherit that protection: the caller composes the message with
/// ordinary Swift interpolation, and by the time it arrives here it is a single
/// opaque `String` that this type stamps `.public`. Without a redaction pass the
/// "privacy-aware wrapper" would be strictly *less* private than the raw API it
/// wraps, and every value any of its ~150 call sites interpolated — an account
/// identifier, a URL with the user's search query, a device token — would be
/// published verbatim.
///
/// So every `.public` message crosses ``DiagnosticRedaction`` before emission.
/// That also bounds the message: an unbounded log line cannot flood the buffer
/// or spend unbounded CPU in redaction.
///
/// The `private:` overloads remain the right tool when a value must reach a
/// local debug session intact; they are `.private` and are not redacted here.
public struct AppLog: Sendable {
    /// The default unified-logging subsystem for the whole app.
    public static let subsystem = "com.chapterflow.ios"

    /// Logical areas of the app, used as the `os.Logger` category.
    public enum Category: String, Sendable, CaseIterable {
        case app
        case network
        case auth
        case reader
        case analytics
        case persistence
        case sync
        case ui
        case notifications
        case billing
    }

    private let logger: os.Logger

    public init(category: Category) {
        self.logger = os.Logger(subsystem: Self.subsystem, category: category.rawValue)
    }

    public init(subsystem: String = AppLog.subsystem, category: String) {
        self.logger = os.Logger(subsystem: subsystem, category: category)
    }

    // MARK: - Public messages (redacted and bounded before emission)

    /// The exact transformation applied to every `.public` message. Exposed so
    /// the guarantee is assertable rather than a claim in a doc comment.
    public static func publicMessage(_ message: String) -> String {
        DiagnosticRedaction.redact(message)
    }

    public func debug(_ message: String) {
        logger.debug("\(Self.publicMessage(message), privacy: .public)")
    }

    public func info(_ message: String) {
        logger.info("\(Self.publicMessage(message), privacy: .public)")
    }

    public func notice(_ message: String) {
        logger.notice("\(Self.publicMessage(message), privacy: .public)")
    }

    public func warning(_ message: String) {
        logger.warning("\(Self.publicMessage(message), privacy: .public)")
    }

    public func error(_ message: String) {
        logger.error("\(Self.publicMessage(message), privacy: .public)")
    }

    public func fault(_ message: String) {
        logger.fault("\(Self.publicMessage(message), privacy: .public)")
    }

    // MARK: - Privacy-aware messages

    /// Logs a public label alongside a value kept `.private` (redacted in release).
    public func debug(_ label: String, private value: String) {
        logger.debug("\(Self.publicMessage(label), privacy: .public): \(value, privacy: .private)")
    }

    public func info(_ label: String, private value: String) {
        logger.info("\(Self.publicMessage(label), privacy: .public): \(value, privacy: .private)")
    }

    public func error(_ label: String, private value: String) {
        logger.error("\(Self.publicMessage(label), privacy: .public): \(value, privacy: .private)")
    }

    /// Logs an `AppError` using its non-sensitive `code` only.
    public func error(_ label: String, _ appError: AppError) {
        logger.error("\(Self.publicMessage(label), privacy: .public): \(appError.code, privacy: .public)")
    }

    // MARK: - Redaction helper

    /// Masks a string for safe inclusion in a `.public` message, keeping only the
    /// last `keepingLast` characters visible (e.g. `redact("secret", keepingLast: 2)`
    /// → `"••••et"`). An empty input yields an empty string.
    public static func redact(_ value: String, keepingLast keep: Int = 0) -> String {
        guard !value.isEmpty else { return "" }
        let keep = max(0, min(keep, value.count))
        let visibleCount = keep
        let maskedCount = value.count - visibleCount
        let masked = String(repeating: "•", count: maskedCount)
        let tail = visibleCount > 0 ? String(value.suffix(visibleCount)) : ""
        return masked + tail
    }

    /// Redacts an email to `••••@domain.com`, preserving only the domain.
    public static func redactEmail(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return redact(email) }
        let domain = email[email.index(after: at)...]
        return "••••@\(domain)"
    }
}
