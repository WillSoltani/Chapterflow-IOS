import Foundation
import Networking
import StoreKit
import Synchronization
import Testing
@testable import PaywallFeature

/// The entitlement-listen half of WP-CONC-AUDIT-01 acceptance 3.
///
/// `PaywallModel.startListening()` holds the StoreKit entitlement stream in a
/// `CoreKit.TaskSlot`. Two properties of that arrangement are what a reader's
/// paywall depends on, and neither was exercised anywhere before this suite —
/// `startListening()` had no test caller at all:
///
/// - re-triggering the listen (every `onAppear` calls it) must not attach a
///   SECOND consumer to the same stream, or one entitlement change fans out
///   into two backend refreshes racing to set the same status;
/// - releasing the model must END the listen. The slot's `isolated deinit`
///   cancels on the main actor; if it ever stopped, a dismissed paywall would
///   keep refreshing entitlements for a screen nobody is looking at — and, on
///   a signed-out account, against a session that is gone.
@Suite("Entitlement listener cancellation")
struct EntitlementListenerCancellationTests {

    @MainActor
    @Test("re-triggering the listen does not attach a second stream consumer", .timeLimit(.minutes(1)))
    func reTriggerDoesNotAttachASecondConsumer() async {
        let source = ScriptedEntitlementSource()
        let model = PaywallModel(storeKitService: source, apiClient: MockAPIClient())

        model.startListening()
        model.startListening()
        model.startListening()

        // Reading `entitlementChanges` is what attaching a consumer costs, so
        // the read count IS the consumer count. No waiting: the guard either
        // held on the way in or it did not.
        #expect(source.streamReadCount == 1)
    }

    @MainActor
    @Test("releasing the model ends the listen", .timeLimit(.minutes(1)))
    func releasingTheModelEndsTheListen() async {
        let source = ScriptedEntitlementSource()

        var model: PaywallModel? = PaywallModel(
            storeKitService: source,
            apiClient: MockAPIClient()
        )
        model?.startListening()

        // The listener has to actually reach `for await` first; a stream that
        // was never consumed would end for the wrong reason and pass vacuously.
        #expect(
            await waitUntil { source.isBeingConsumed },
            "the listener never began consuming the entitlement stream"
        )

        model = nil

        // A listener that outlived its model FAILS here rather than hanging the
        // run: the wait has its own deadline. `.timeLimit` alone would not do
        // it — it cancels the test's task, and a wait that ignores cancellation
        // parks forever anyway.
        #expect(
            await waitUntil { source.didEndStream },
            "the entitlement listener outlived the model that owned it"
        )
    }
}

// MARK: - Doubles

/// A `StoreKitServicing` whose entitlement stream can be observed for how many
/// consumers attached and whether the consumption ever ended.
///
/// A plain `Sendable` final class over a `Mutex` — no `@unchecked` opt-out, so
/// the concurrency ratchet stays honest about what this file costs.
private final class ScriptedEntitlementSource: StoreKitServicing, Sendable {

    private struct State {
        var streamReads = 0
        var consuming = false
        var ended = false
    }

    private let state = Mutex(State())
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        self.stream = stream
        self.continuation = continuation
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.ended = true }
        }
    }

    var entitlementChanges: AsyncStream<Void> {
        state.withLock {
            $0.streamReads += 1
            $0.consuming = true
        }
        return stream
    }

    var streamReadCount: Int { state.withLock { $0.streamReads } }
    var isBeingConsumed: Bool { state.withLock { $0.consuming } }
    var didEndStream: Bool { state.withLock { $0.ended } }

    // MARK: StoreKitServicing

    func loadProducts() async throws -> [Product] { [] }
    func purchase(_ product: Product) async throws -> PurchaseResult { .userCancelled }
    func restorePurchases() async throws -> RestoreResult { .nothingToRestore }
    func verifyCurrentEntitlements() async throws -> [StoreKitTransactionOutcome] { [] }
    func currentSubscriptionStatus() async throws -> PaywallFeature.SubscriptionStatus { .notSubscribed }
    func currentTransactionID() async -> UInt64? { nil }
}

/// Waits for `condition`, with a bound, and reports whether it came true.
///
/// The bound is the point: teardown here is driven by a deallocation and an
/// `isolated deinit` hop, which no continuation the test owns can be resumed
/// from. A wait without its own bound would park the run instead of failing it.
///
/// The budget is counted in checks, not read from a clock. Package tests share one
/// main actor, and a synchronous sibling can hold it for seconds on a loaded CI
/// runner. A clock would charge that stall to work that never got a turn.
@MainActor
private func waitUntil(
    within timeout: Duration = .seconds(5),
    _ condition: @Sendable () -> Bool
) async -> Bool {
    let interval = Duration.milliseconds(2)
    for _ in 0..<Int(timeout / interval) {
        if condition() { return true }
        try? await Task.sleep(for: interval)
    }
    return condition()
}
