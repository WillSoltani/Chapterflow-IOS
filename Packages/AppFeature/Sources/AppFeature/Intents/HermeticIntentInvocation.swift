import Foundation

// MARK: - AppModel seam

extension AppModel {
    /// Performs the App Intent the XCUI lane named for **this** activation.
    ///
    /// Compiled away outside DEBUG, and inert in DEBUG unless the fully
    /// hermetic XCUITest boundary is active, so a real launch can never reach
    /// it. Called from the same two places every other activation-seam consumer
    /// is (``startRootServices`` for the cold launch, whose initial `.active`
    /// never fires as a change, and the `scenePhase` `.active` branch for every
    /// foreground after it), which is exactly what makes the lane able to tell
    /// a cold invocation from a warm one.
    func consumeHermeticIntentInvocation() {
        #if DEBUG
        HermeticIntentInvocation.consumeNext()
        #endif
    }
}

#if DEBUG

// MARK: - HermeticIntentInvocation

/// The XCUITest seam that stands in for Siri.
///
/// A UI test cannot ask Siri to run a shortcut, and it cannot deliver a URL to
/// an app that is already running. What it CAN do is name, at launch, the
/// sequence of intents to invoke — one per activation. This seam consumes that
/// sequence and runs the **real** `perform()` of the real intent type, so the
/// lane exercises production code from the intent body onward: the same store
/// write, the same `AppRootView` observation, the same typed router. Nothing
/// about the destination, the gating or the replay is simulated.
///
/// It only ever *invokes* an intent. It cannot choose a destination, skip a
/// gate, or write account state — everything after `perform()` is production.
@MainActor
enum HermeticIntentInvocation {
    /// Comma-separated intent names, consumed one per activation.
    static let sequenceKey = "CF_UITEST_INTENT_SEQUENCE"

    private static let stubServerKey = "CF_STUB_SERVER"
    private static let hermeticConfigurationKey = "CF_HERMETIC_TEST_CONFIGURATION"

    /// How many activations have already consumed an entry. In-memory, so a
    /// relaunch starts the sequence over — which is what a cold launch means.
    private static var consumedCount = 0

    static func consumeNext(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard let name = nextName(environment: environment) else { return }
        Task { await invoke(named: name) }
    }

    /// Split out so the selection logic is testable without launching anything.
    static func nextName(
        environment: [String: String],
        alreadyConsumed: Int? = nil
    ) -> String? {
        guard environment[stubServerKey] == "1",
              environment[hermeticConfigurationKey] == "1",
              let raw = environment[sequenceKey] else {
            return nil
        }
        let names = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let index = alreadyConsumed ?? consumedCount
        guard index < names.count else { return nil }
        if alreadyConsumed == nil { consumedCount += 1 }
        return names[index]
    }

    private static func invoke(named name: String) async {
        switch name {
        case "openLibrary": _ = try? await StartDailyReadingIntent().perform()
        case "browseAudio": _ = try? await StartAudioNarrationIntent().perform()
        case "startReview": _ = try? await StartReviewIntent().perform()
        default:            break
        }
    }
}

#endif
