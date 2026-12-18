import AppIntents

// MARK: - ControlWidgetIntents
//
// App Intents that back the iOS 18 Control Center / Lock Screen / Action Button controls.
// These are compiled only in the ChapterflowWidgets extension target.
//
// The controls themselves are NOT registered in `ChapterflowWidgetsBundle` (P8.9 is
// held until a control can prove which account it acts for), so these intents back
// nothing a reader can add. Each one writes nothing and routes nowhere. They stay
// declared only so a control cached by an earlier build fails closed, and each is
// `isDiscoverable = false` so the Shortcuts app does not offer an action that does
// nothing (CL-104). `scripts/verify-app-intents-metadata.sh` reads the built widget
// metadata and fails if any of the three becomes discoverable.

// MARK: - StartReadingControlIntent

/// "Start reading" control — opens ChapterFlow and asks the reader to choose a book.
///
/// Cached legacy control. Account ownership is unavailable in the extension,
/// so it opens the app without emitting a cross-account routing command.
struct StartReadingControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Reading"
    /// The control is unregistered; offering this in Shortcuts would be inert (CL-104).
    static let isDiscoverable = false
    static let description = IntentDescription(
        "Opens ChapterFlow so you can choose a book.",
        categoryName: "Reading"
    )
    // The app opens; nothing is routed, because nothing is written.
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        return .result(dialog: "Opening ChapterFlow. Choose a book to continue.")
    }
}

// MARK: - StartReviewControlIntent

/// "Review now" control — opens ChapterFlow's spaced-repetition review session.
///
/// Cached legacy control that opens the app without ownerless routing state.
struct StartReviewControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Review Now"
    /// The control is unregistered; offering this in Shortcuts would be inert (CL-104).
    static let isDiscoverable = false
    static let description = IntentDescription(
        "Opens ChapterFlow so you can choose Reviews.",
        categoryName: "Reviews"
    )
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        return .result(dialog: "Opening ChapterFlow. Choose Reviews to continue.")
    }
}

// MARK: - ToggleAudioControlIntent

/// Audio play/pause toggle for the (unregistered) Control Center audio control.
///
/// Runs inline in the extension process (`openAppWhenRun = false`) and changes
/// nothing: a cached control cannot prove which account owns the active player,
/// so it writes no App Group key and starts or stops no playback. It says so in
/// its spoken response.
struct ToggleAudioControlIntent: SetValueIntent {
    static let title: LocalizedStringResource = "Toggle Audio Narration"
    /// It changes no playback; offering it in Shortcuts would be inert (CL-104).
    static let isDiscoverable = false
    static let description = IntentDescription(
        "Audio controls are unavailable until ChapterFlow can verify the active account.",
        categoryName: "Reading"
    )
    // Runs inline so the toggle flips without launching the app.
    static let openAppWhenRun = false

    @Parameter(title: "Is Playing")
    var value: Bool

    init() {}

    func perform() async throws -> some IntentResult {
        // Cached controls cannot prove which account owns the active player.
        // Preserve all legacy App Group values and make no playback mutation.
        return .result(
            dialog: "Audio can’t be controlled here yet. Open ChapterFlow to continue."
        )
    }
}
