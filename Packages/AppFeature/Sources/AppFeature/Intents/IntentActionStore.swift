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

// MARK: - IntentStoreScope

/// Resolves the store an App Intent publishes into.
///
/// Production always resolves to ``IntentActionStore/shared`` — there is one
/// mailbox and one app process, and nothing binds ``override`` outside tests.
///
/// ## Why this exists
///
/// `IntentActionStore.shared` is process-wide, and PRODUCTION code nulls it:
/// `SessionCoordinator.clearAccountPresentationState()` clears the pending
/// route on every sign-out and every account switch, which is correct — one
/// reader's queued destination must not survive into the next account. But it
/// means a test that drives a real `perform()` and then reads `.shared` back is
/// racing every other suite that signs out, and several do. `.serialized`
/// orders tests WITHIN a suite; it gives no isolation from another suite
/// running in parallel, so that read was a coin flip under
/// `swift test --parallel`.
///
/// A task-local fixes it where the problem is — the assertion's dependency on
/// process-wide state — without loosening what is asserted: the intent's real
/// body still runs, still hops to the main actor, still writes through the same
/// `prepare…(in:)` seam. The binding is scoped to the task that awaits
/// `perform()`, so a concurrent teardown has nothing of this test's to clear.
enum IntentStoreScope {

    /// Bound by tests, for the duration of one `perform()`. Never bound in
    /// production: no product code calls `withValue`.
    @TaskLocal static var override: IntentActionStore?

    /// The store `perform()` writes into.
    @MainActor
    static var current: IntentActionStore { override ?? .shared }
}

// MARK: - AppModel drain

extension AppModel {

    /// Consumes a typed route an App Intent published BEFORE the root view first
    /// evaluated its body.
    ///
    /// `AppRootView` observes ``IntentActionStore/pendingRoute`` with
    /// `.onChange`, and `.onChange` does not deliver a value that was already
    /// present at the first body pass. For an `openAppWhenRun` intent the system
    /// launches the app and THEN calls `perform()`; when that write lands before
    /// the first render — the ordering a Siri-initiated cold launch produces —
    /// the route was never observed and never routed. Siri had already said
    /// "Opening your library" and the app opened to Home: the half-working Siri
    /// surface WP-INTENTS-01 exists to remove.
    ///
    /// Exactly the failure this app already knows: the quick action (#6) and the
    /// Reading Focus flag (#7b) are consumed from ``startRootServices`` for the
    /// same reason, because the initial `.active` never arrives as a *change*.
    /// Entry #7 shipped without the equivalent. This is it.
    ///
    /// Consume-and-clear, so running here AND from the `.onChange` that follows
    /// routes the destination exactly once; a second pass finds an empty mailbox.
    public func consumePendingIntentRoute(from store: IntentActionStore = .shared) {
        guard let route = store.pendingRoute else { return }
        store.pendingRoute = nil
        handle(intentRoute: route)
    }
}
