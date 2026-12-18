import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit
import Persistence

// MARK: - Superseded-state helpers (self-contained for this suite)

private final class SupersedeStubClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try JSONCoding.decoder.decode(T.self, from: await handler(endpoint))
    }
}

/// One-shot cross-isolation signal, awaited without polling.
private final class Signal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    init() { (stream, continuation) = AsyncStream<Void>.makeStream() }
    func fire() { continuation.yield(()); continuation.finish() }
    func wait() async { for await _ in stream { break } }
}

/// A one-shot gate whose `wait()` suspends until `open()` — and, unlike an
/// `AsyncStream`, does NOT resume on task cancellation. This keeps a superseded
/// (cancelled) fetch parked until the test releases it, so it cannot populate
/// the shared repository cache ahead of the replacement fetch.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    func open() {
        lock.lock()
        let cont = continuation
        continuation = nil
        opened = true
        lock.unlock()
        cont?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened { lock.unlock(); cont.resume() } else { continuation = cont; lock.unlock() }
        }
    }
}

private actor CallLog {
    private var count = 0
    private(set) var firstObservedCancellation = false
    func nextIndex() -> Int { count += 1; return count }
    func recordFirstCancelled(_ cancelled: Bool) { firstObservedCancellation = cancelled }
}

private func supersedeDefaults() -> UserDefaults {
    // swiftlint:disable:next force_unwrapping
    UserDefaults(suiteName: "com.chapterflow.test.\(UUID().uuidString)")!
}

private func promotedTier(_ tier: TierKey) -> TierState {
    TierState(currentTier: tier, nextTier: TierNextProgress(name: .luminary))
}

// MARK: - Account A→B superseded-state proof

@Suite("TierModel superseded state")
@MainActor
struct TierModelSupersededStateTests {

    /// Account A's fetch is in flight and gets superseded by account B. When A
    /// finally *resolves* without throwing (e.g. served from cache), the
    /// cancellation guard in `performFetch` must stop it from committing A's
    /// tier or firing A's promotion celebration over the active account B.
    /// Without the guard, A overwrites B — a wrong-account exposure.
    @Test("a superseded account-A fetch cannot commit over active account B")
    func supersededAccountFetchDoesNotCommit() async {
        let firstEntered = Signal()
        let releaseFirst = Gate()
        let firstReturned = Signal()
        let log = CallLog()
        let defaults = supersedeDefaults()

        let client = SupersedeStubClient { endpoint in
            guard endpoint.path == "/book/me/tier" else { throw AppError.notFound }
            let index = await log.nextIndex()
            if index == 1 {
                // Account A: park (ignoring cancellation) until released, then
                // resolve WITHOUT throwing, even though the task was cancelled
                // by the account-B re-trigger.
                firstEntered.fire()
                await releaseFirst.wait()
                await log.recordFirstCancelled(Task.isCancelled)
                firstReturned.fire()
                return try JSONCoding.encoder.encode(TierResponse(tier: promotedTier(.analyst)))
            }
            // Account B resolves immediately.
            return try JSONCoding.encoder.encode(TierResponse(tier: promotedTier(.synthesizer)))
        }
        let presenter = CelebrationPresenter()
        // This account last celebrated `reader`, so its promotion to
        // synthesizer is a real tier-up (the route has no promotion flag).
        let store = KeyValueStore(defaults: defaults, keyPrefix: "account.b.")
        try? store.set("reader", forKey: TierModel.celebratedTierKey(account: "b"))
        let sut = TierModel(
            repository: EngagementRepository(apiClient: client, modelContainer: nil),
            celebrationPresenter: presenter,
            celebrationStore: store,
            accountKey: "b"
        )

        sut.load()
        await firstEntered.wait()          // account A parked in flight
        sut.load()                         // account B — cancels A, starts B
        await waitUntil { if case .loaded = sut.loadState { return true } else { return false } }
        #expect(sut.currentTier == .synthesizer, "Account B must be the committed state")

        // Release the superseded account-A fetch; it resolves while cancelled.
        releaseFirst.open()
        await firstReturned.wait()
        #expect(await log.firstObservedCancellation, "Account A resolved while cancelled")
        // Let the superseded task's continuation run past the cancellation guard.
        for _ in 0..<8 { await Task.yield() }

        // B must remain the truth — A neither overwrote the tier nor fired its
        // promotion celebration.
        #expect(sut.currentTier == .synthesizer)
        #expect(store.value(String.self, forKey: TierModel.celebratedTierKey(account: "b")) == "synthesizer")
        if case .tierUp(let newTier, _) = presenter.currentEvent {
            #expect(newTier == "synthesizer", "Only account B's celebration may present")
        } else {
            Issue.record("Expected account B's tierUp celebration to be presented")
        }
    }
}
