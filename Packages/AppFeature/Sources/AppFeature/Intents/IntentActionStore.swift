import SwiftUI
import CoreKit

// MARK: - IntentRoute

/// The complete set of destinations an App Intent may ask the app to open.
///
/// Deliberately **payload-free**. Every case is a bare destination, so an
/// intent running in the app process structurally cannot smuggle a book id,
/// chapter number or account identifier out of ownerless App Group state and
/// into navigation — the class of replay WP-ID-01A closed. A route that needs
/// an identity has to arrive through a signed, account-bound entry point
/// (`DeepLink`, Handoff), not through Siri.
///
/// Each case maps totally onto one `AppNavigationRequest` in ``AppRouter``, so
/// an intent has no way to reach a destination the typed router does not own
/// and no way to reach nothing at all: there is no `nil` arm in the mapping.
public enum IntentRoute: String, Sendable, Equatable, Hashable, CaseIterable {
    /// The reader's OWN library index. Private authority: a signed-out device
    /// cannot open it, so the request waits for sign-in rather than quietly
    /// substituting the public catalog for what the phrase actually named.
    case personalLibrary
    /// The spaced-repetition reviews tab.
    case reviews
}

// MARK: - AudioPlayRequest

/// Parameters needed to start audio narration from an App Intent.
public struct AudioPlayRequest: Sendable, Equatable {
    public let bookId: String
    public let chapterNumber: Int

    public init(bookId: String, chapterNumber: Int) {
        self.bookId = bookId
        self.chapterNumber = chapterNumber
    }
}

// MARK: - IntentActionStore

/// Singleton @Observable store that App Intents write into and AppRootView reads.
///
/// Intent `perform()` methods hop onto @MainActor via `await MainActor.run { }`
/// to mutate this store. AppRootView observes the properties via `.onChange(of:)`
/// and hands the route to `AppModel.handle(intentRoute:)` — which is the same
/// WP-NAV-02 typed machinery every other external entry point goes through. The
/// store is a one-slot mailbox, never a second navigation owner: it holds no
/// tab, no stack and no pending-auth state.
///
/// Only `openAppWhenRun: true` intents use this store — they run in the main app
/// process so the store is reachable. Inline intents use App Group UserDefaults
/// instead (see ``IntentKeys``).
@Observable
@MainActor
public final class IntentActionStore {
    public static let shared = IntentActionStore()
    init() {}

    /// The typed destination an intent asked for. Cleared by AppRootView before
    /// the route is dispatched, so a replay cannot double-route.
    public var pendingRoute: IntentRoute?

    /// Start audio at this book/chapter. Cleared by AppRootView after dispatch.
    public var pendingAudioPlay: AudioPlayRequest?
}
