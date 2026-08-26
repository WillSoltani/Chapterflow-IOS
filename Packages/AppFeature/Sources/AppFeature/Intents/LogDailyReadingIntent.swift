import AppIntents

// MARK: - LogDailyReadingIntent

/// Legacy intent retained so previously donated shortcuts fail closed.
/// New shortcut donations omit it until reading minutes can carry account
/// ownership across the extension boundary in WP-ID-01B.
///
/// ## Why it does not log
///
/// The name promises a durable claim — "I read 20 minutes" — that this process
/// cannot honestly make. Reading time is owned by `ReadingSessionController` and
/// confirmed by the server; an inline intent has no session, no account scope
/// and no server round-trip, so anything it wrote would be an ownerless number
/// credited to whoever opened the app next. The honest subset is therefore the
/// empty one: it writes nothing, routes nowhere, and **says so** in the title,
/// the parameter summary and the spoken response. Pinned by
/// `LogDailyReadingIntentTests` — an assertion that this intent publishes no
/// route and no reading write.
public struct LogDailyReadingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Reading time logging unavailable"
    public static let description = IntentDescription(
        "Reading time logging from Siri is temporarily unavailable.",
        categoryName: "Reading"
    )
    /// Keep cached invocations inline and explicit; do not emit ownerless data.
    public static let openAppWhenRun = false

    @Parameter(title: "Minutes read", description: "How many minutes did you read?", default: 20)
    public var minutesRead: Int

    /// Names the one parameter and, in the same breath, declines it. A summary
    /// that read "Log \(\.$minutesRead) minutes" would promise in the Shortcuts
    /// editor exactly the write this intent refuses to make.
    public static var parameterSummary: some ParameterSummary {
        Summary("Log \(\.$minutesRead) minutes of reading — unavailable from Siri")
    }

    public init() {}

    public func perform() async throws -> some IntentResult {
        return .result(
            dialog: "Reading time can’t be logged from Siri yet."
        )
    }
}
