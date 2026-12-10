/// Coarse build identity safe to expose in local configuration diagnostics.
public enum AppBuildConfiguration: String, Equatable, Sendable {
    case debug
    case nonDebug = "non_debug"
}

/// A redacted snapshot of bootstrap validation and service readiness.
///
/// The record intentionally has no raw configuration, URL, Cognito identifier,
/// token, credential, request body, or personal-data field.
public struct AppConfigurationDiagnosticRecord: Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case valid
        case invalid
    }

    /// The support code a Debug build's setup screen shows.
    public static let debugSupportCode = "CF-DEV-CFG-001"
    /// The support code every non-Debug build shows: a production code with no
    /// `DEV` in it (CR2-merged-candidate-build-02).
    public static let releaseSupportCode = "CF-CFG-001"

    public let status: Status
    public let buildConfiguration: AppBuildConfiguration
    public let issues: [AppConfigurationIssue]
    public let liveServicesConstructed: Bool

    /// Chosen by the build configuration alone. It stays structurally fixed:
    /// no initializer accepts a caller-supplied code.
    public var supportCode: String {
        switch buildConfiguration {
        case .debug: Self.debugSupportCode
        case .nonDebug: Self.releaseSupportCode
        }
    }

    public init(
        status: Status,
        buildConfiguration: AppBuildConfiguration,
        issues: [AppConfigurationIssue],
        liveServicesConstructed: Bool
    ) {
        self.status = status
        self.buildConfiguration = buildConfiguration
        self.issues = issues
        self.liveServicesConstructed = liveServicesConstructed
    }
}

/// Optional sink for privacy-safe configuration diagnostics.
/// Recording failures are deliberately ignored by the bootstrap boundary.
public protocol AppConfigurationDiagnosticsRecording: Sendable {
    func record(_ record: AppConfigurationDiagnosticRecord) throws
}

public struct NoopAppConfigurationDiagnosticsRecorder: AppConfigurationDiagnosticsRecording {
    public init() {}

    public func record(_ record: AppConfigurationDiagnosticRecord) throws {}
}
