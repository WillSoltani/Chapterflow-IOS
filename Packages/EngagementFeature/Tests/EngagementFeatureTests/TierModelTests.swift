import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit
import Persistence

// MARK: - Test helpers

private final class StubAPIClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let data = try await handler(endpoint)
        return try JSONCoding.decoder.decode(T.self, from: data)
    }
}

private func makeTierRepository(tier: TierState) -> EngagementRepository {
    let client = StubAPIClient { endpoint in
        switch endpoint.path {
        case "/book/me/tier":
            return try JSONCoding.encoder.encode(TierResponse(tier: tier))
        default:
            throw AppError.notFound
        }
    }
    return EngagementRepository(apiClient: client, modelContainer: nil)
}

private func isolatedDefaults() -> UserDefaults {
    // UUID-based suite so parallel tests never share state.
    // swiftlint:disable:next force_unwrapping
    return UserDefaults(suiteName: "com.chapterflow.test.\(UUID().uuidString)")!
}

/// The deployed analyst body (`me/tier/route.ts:16-36`, `_lib/tier-repo.ts:374-434`).
private let deployedAnalystBody = Data(#"""
{"currentTier":"analyst","currentTierDisplay":"Analyst","loopsCompleted":31,"avgQuizScore":78,"categoriesExplored":3,
 "nextTier":{"name":"synthesizer","displayName":"Synthesizer","loopsRequired":100,"loopsRemaining":69,"loopsPercent":31,
             "avgScoreRequired":75,"avgScoreMet":true,"categoriesRequired":5,"categoriesRemaining":2,"categoriesPercent":60},
 "tiers":[{"name":"reader","displayName":"Reader","loopsRequired":0,"avgScoreRequired":0,"categoriesRequired":0,
           "identityStatement":"I'm engaging with ideas","reached":true}]}
"""#.utf8)

private func tierState(_ tier: TierKey) -> TierState {
    TierState(currentTier: tier, nextTier: TierNextProgress(name: .luminary))
}

private func analystState() -> TierState {
    // swiftlint:disable:next force_try
    try! JSONCoding.decoder.decode(TierResponse.self, from: deployedAnalystBody).tier
}

/// A repository whose tier answer the test can change between loads.
private final class TierSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var tiers: [TierKey]
    init(_ tiers: [TierKey]) { self.tiers = tiers }
    func next() -> TierKey {
        lock.lock(); defer { lock.unlock() }
        return tiers.count > 1 ? tiers.removeFirst() : tiers[0]
    }
}

private func sequencedRepository(_ sequence: TierSequence) -> EngagementRepository {
    let client = StubAPIClient { endpoint in
        guard endpoint.path == "/book/me/tier" else { throw AppError.notFound }
        return try JSONCoding.encoder.encode(TierResponse(tier: tierState(sequence.next())))
    }
    return EngagementRepository(apiClient: client, modelContainer: nil)
}

// MARK: - TierModel load tests

@Suite("TierModel load state")
@MainActor
struct TierModelLoadTests {

    @Test("initial state is .loading")
    func initialStateIsLoading() {
        let sut = TierModel(
            repository: makeTierRepository(tier: analystState()),
            celebrationPresenter: CelebrationPresenter()
        )
        if case .loading = sut.loadState {
            // pass
        } else {
            Issue.record("Expected .loading on init")
        }
    }

    @Test("transitions to .loaded after successful fetch")
    func transitionsToLoaded() async throws {
        let sut = TierModel(
            repository: makeTierRepository(tier: analystState()),
            celebrationPresenter: CelebrationPresenter()
        )
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        if case .loaded(let state) = sut.loadState {
            #expect(state.currentTier == .analyst)
        } else {
            Issue.record("Expected .loaded after successful fetch")
        }
    }

    @Test("transitions to .error on network failure")
    func transitionsToError() async throws {
        let client = StubAPIClient { _ in throw AppError.offline }
        let repo = EngagementRepository(apiClient: client, modelContainer: nil)
        let sut = TierModel(repository: repo, celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        if case .error = sut.loadState {
            // pass
        } else {
            Issue.record("Expected .error when network fails and no cache")
        }
    }

    @Test("refresh force-updates the loaded state")
    func refreshUpdatesState() async throws {
        let sut = TierModel(
            repository: makeTierRepository(tier: analystState()),
            celebrationPresenter: CelebrationPresenter()
        )
        sut.load()
        await waitUntil { if case .loading = sut.loadState { return false } else { return true } }
        await sut.refresh()
        if case .loaded(let state) = sut.loadState {
            #expect(state.currentTier == .analyst)
        } else {
            Issue.record("Expected .loaded after refresh")
        }
    }
}

// MARK: - Rapid re-trigger cancellation (TaskSlot integration)

/// One-shot cross-isolation signal, awaited without polling.
private final class Signal: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    init() { (stream, continuation) = AsyncStream<Void>.makeStream() }
    func fire() { continuation.yield(()); continuation.finish() }
    func wait() async { for await _ in stream { break } }
}

private actor CallLog {
    private var count = 0
    private(set) var firstObservedCancellation = false
    func nextIndex() -> Int { count += 1; return count }
    func recordFirstCancelled(_ cancelled: Bool) { firstObservedCancellation = cancelled }
}

@Suite("TierModel rapid re-trigger")
@MainActor
struct TierModelReTriggerTests {

    /// Re-triggering `load()` while the first fetch is still in flight must
    /// cancel the prior task. Deterministic: the first fetch parks on a
    /// cancellation-sensitive sleep and signals through gates — no fixed
    /// timing window, no sleeps racing an assertion.
    @Test("re-triggering load cancels the prior in-flight fetch")
    func reTriggerCancelsPriorFetch() async {
        let firstEntered = Signal()
        let firstSettled = Signal()
        let log = CallLog()

        let client = StubAPIClient { endpoint in
            guard endpoint.path == "/book/me/tier" else { throw AppError.notFound }
            let index = await log.nextIndex()
            if index == 1 {
                firstEntered.fire()
                // Woken immediately when the task is cancelled by the re-trigger.
                try? await Task.sleep(for: .seconds(60))
                await log.recordFirstCancelled(Task.isCancelled)
                firstSettled.fire()
                throw CancellationError()
            }
            return try JSONCoding.encoder.encode(TierResponse(tier: analystState()))
        }
        let sut = TierModel(
            repository: EngagementRepository(apiClient: client, modelContainer: nil),
            celebrationPresenter: CelebrationPresenter()
        )

        sut.load()
        await firstEntered.wait()   // first fetch is parked in flight
        sut.load()                  // still .loading → re-trigger → cancels the first
        await firstSettled.wait()   // first task woke via cancellation

        #expect(await log.firstObservedCancellation)
        // The replacement fetch still resolves the model to a loaded state.
        await waitUntil { if case .loaded = sut.loadState { return true } else { return false } }
        if case .loaded(let state) = sut.loadState {
            #expect(state.currentTier == .analyst)
        } else {
            Issue.record("Expected the replacement fetch to load successfully")
        }
    }
}

// MARK: - TierModel derived state tests

@Suite("TierModel derived state")
@MainActor
struct TierModelDerivedStateTests {

    /// Red-team B (CR1-09): no `.reader` default, no invented overall fraction,
    /// and the per-metric numbers are exactly the server's.
    @Test("the tier screen shows server metrics and no tier before load or after a failed one")
    func tierScreenShowsServerMetricsAndNoTierBeforeLoad() async throws {
        let sut = TierModel(repository: makeTierRepository(tier: analystState()), celebrationPresenter: CelebrationPresenter())
        #expect(sut.currentTier == nil)
        #expect(sut.nextTier == nil)
        #expect(sut.nextTier?.loopsPercent == nil)
        #expect(!sut.isTopTier)

        await sut.refresh()
        #expect(sut.currentTier == .analyst)
        let next = sut.nextTier
        #expect(next?.name == .synthesizer)
        #expect(next?.loopsRequired == 100)
        #expect(next?.avgScoreMet == true)
        // V2-22: `loopsFraction` / `categoriesFraction` had no production caller
        // and were removed; the screen's fractions are `TierView.metricRows` below.
        #expect(next?.loopsPercent == 31)       // the server's loopsPercent, not loops/required
        #expect(next?.categoriesPercent == 60)  // the server's categoriesPercent
        guard case .loaded(let state) = sut.loadState else {
            Issue.record("expected the deployed body to load")
            return
        }
        let rows = TierView.metricRows(state, next: try #require(state.nextTier))
        #expect(rows.map(\.value) == ["31 / 100", "78% / 75%", "3 / 5"])
        #expect(rows.map(\.fraction) == [0.31, nil, 0.60])

        let failing = TierModel(
            repository: EngagementRepository(apiClient: StubAPIClient { _ in throw AppError.server(code: "boom", message: "", requestId: nil) }),
            celebrationPresenter: CelebrationPresenter()
        )
        await failing.refresh()
        #expect(failing.currentTier == nil, "a failed load must not show any tier as the user's")
        guard case .error = failing.loadState else {
            Issue.record("expected .error after a failed first load")
            return
        }
    }

    @Test("the top tier is the server's null nextTier; an absent nextTier is unknown")
    func topTierOnlyWhenServerSaysSo() async {
        let top = TierModel(
            repository: makeTierRepository(tier: TierState(currentTier: .luminary, isTopTier: true)),
            celebrationPresenter: CelebrationPresenter()
        )
        await top.refresh()
        #expect(top.isTopTier)
        #expect(top.nextTier == nil)

        let unknown = TierModel(
            repository: makeTierRepository(tier: TierState(currentTier: .analyst)),
            celebrationPresenter: CelebrationPresenter()
        )
        await unknown.refresh()
        #expect(!unknown.isTopTier)
        #expect(unknown.nextTier == nil)
        #expect(unknown.nextTier?.loopsPercent == nil)
    }

    @Test("a refresh that fails after a successful load is surfaced, and the loaded tier stays")
    func refreshFailureAfterLoadIsSurfaced() async {
        let fail = TierSequenceFlag()
        let client = StubAPIClient { _ in
            if fail.isOn { throw AppError.server(code: "server_error", message: "", requestId: nil) }
            return try JSONCoding.encoder.encode(TierResponse(tier: analystState()))
        }
        let sut = TierModel(repository: EngagementRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
        await sut.refresh()
        #expect(sut.refreshFailure == nil)
        #expect(sut.freshness?.isFromCache == false)
        fail.isOn = true
        await sut.refresh()
        #expect(sut.refreshFailure != nil)
        #expect(sut.currentTier == .analyst)
    }

    @Test("Try Again after a failed load actually loads again")
    func retryAfterErrorLoads() async {
        let fail = TierSequenceFlag()
        fail.isOn = true
        let client = StubAPIClient { _ in
            if fail.isOn { throw AppError.server(code: "server_error", message: "", requestId: nil) }
            return try JSONCoding.encoder.encode(TierResponse(tier: analystState()))
        }
        let sut = TierModel(repository: EngagementRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
        sut.load()
        await waitUntil { if case .error = sut.loadState { return true } else { return false } }
        fail.isOn = false
        sut.load()
        await waitUntil { if case .loaded = sut.loadState { return true } else { return false } }
        #expect(sut.currentTier == .analyst)
    }
}

private final class TierSequenceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

// MARK: - TierModel celebration guard tests

@Suite("TierModel celebration guard (per account)")
@MainActor
struct TierModelCelebrationTests {

    private func store(_ defaults: UserDefaults, account: String) -> KeyValueStore {
        KeyValueStore(defaults: defaults, keyPrefix: "account.\(account).")
    }

    @Test("the first tier an account is seen at is recorded without a celebration")
    func firstSightDoesNotCelebrate() async {
        let presenter = CelebrationPresenter()
        let sut = TierModel(
            repository: sequencedRepository(TierSequence([.analyst])),
            celebrationPresenter: presenter,
            celebrationStore: store(isolatedDefaults(), account: "a"),
            accountKey: "a"
        )
        await sut.refresh()
        #expect(!presenter.isPresenting)
    }

    @Test("a tier above the account's last celebrated tier fires one tierUp, once")
    func promotionCelebratesOnce() async {
        let presenter = CelebrationPresenter()
        let sut = TierModel(
            repository: sequencedRepository(TierSequence([.reader, .analyst, .analyst])),
            celebrationPresenter: presenter,
            celebrationStore: store(isolatedDefaults(), account: "a"),
            accountKey: "a"
        )
        await sut.refresh()
        #expect(!presenter.isPresenting)
        await sut.refresh()
        #expect(presenter.currentEvent == .tierUp(newTier: "analyst", previousTier: "reader"))
        presenter.dismissAll()
        await sut.refresh()
        #expect(!presenter.isPresenting, "the same tier must not celebrate twice")
    }

    /// Red-team Z: one process, two accounts, ONE defaults suite. With the old
    /// process-global key, account A's "analyst" suppressed account B's own
    /// promotion to analyst.
    @Test("the celebration guard is per account")
    func tierCelebrationGuardIsPerAccount() async {
        let defaults = isolatedDefaults()

        let presenterA = CelebrationPresenter()
        let modelA = TierModel(
            repository: sequencedRepository(TierSequence([.reader, .analyst])),
            celebrationPresenter: presenterA,
            celebrationStore: store(defaults, account: "a"),
            accountKey: "a"
        )
        await modelA.refresh()
        await modelA.refresh()
        #expect(presenterA.currentEvent == .tierUp(newTier: "analyst", previousTier: "reader"))

        let presenterB = CelebrationPresenter()
        let modelB = TierModel(
            repository: sequencedRepository(TierSequence([.reader, .analyst])),
            celebrationPresenter: presenterB,
            celebrationStore: store(defaults, account: "b"),
            accountKey: "b"
        )
        await modelB.refresh()
        await modelB.refresh()
        #expect(presenterB.currentEvent == .tierUp(newTier: "analyst", previousTier: "reader"),
                "account B's own promotion must celebrate whatever account A celebrated")
        #expect(defaults.object(forKey: "com.chapterflow.tier.celebratedTier") == nil)
        #expect(UserDefaults.standard.object(forKey: "com.chapterflow.tier.celebratedTier") == nil)
        // The guard lives in each account's INJECTED store (never UserDefaults.standard).
        #expect(store(defaults, account: "a").value(String.self, forKey: TierModel.celebratedTierKey(account: "a")) == "analyst")
        #expect(store(defaults, account: "b").value(String.self, forKey: TierModel.celebratedTierKey(account: "b")) == "analyst")
    }

    /// The storage key itself names the account: even two accounts handed the
    /// SAME store instance keep separate guards.
    @Test("the celebration key is the account's own, even inside one shared store")
    func celebrationKeyNamesTheAccount() async {
        let shared = store(isolatedDefaults(), account: "shared")
        let presenterA = CelebrationPresenter()
        let modelA = TierModel(
            repository: sequencedRepository(TierSequence([.reader, .analyst])),
            celebrationPresenter: presenterA, celebrationStore: shared, accountKey: "a"
        )
        await modelA.refresh()
        await modelA.refresh()
        #expect(presenterA.currentEvent == .tierUp(newTier: "analyst", previousTier: "reader"))

        let presenterB = CelebrationPresenter()
        let modelB = TierModel(
            repository: sequencedRepository(TierSequence([.reader, .analyst])),
            celebrationPresenter: presenterB, celebrationStore: shared, accountKey: "b"
        )
        await modelB.refresh()
        await modelB.refresh()
        #expect(presenterB.currentEvent == .tierUp(newTier: "analyst", previousTier: "reader"))
    }

    @Test("without an account store no tier-up is ever celebrated")
    func noStoreNoCelebration() async {
        let presenter = CelebrationPresenter()
        let sut = TierModel(
            repository: sequencedRepository(TierSequence([.reader, .analyst])),
            celebrationPresenter: presenter
        )
        await sut.refresh()
        await sut.refresh()
        #expect(!presenter.isPresenting)
    }

    @Test("an unknown tier neither celebrates nor overwrites the record")
    func unknownTierDoesNotCelebrate() async {
        let presenter = CelebrationPresenter()
        let defaults = isolatedDefaults()
        let sut = TierModel(
            repository: sequencedRepository(TierSequence([.analyst, .unknown("oracle"), .analyst])),
            celebrationPresenter: presenter,
            celebrationStore: store(defaults, account: "a"),
            accountKey: "a"
        )
        await sut.refresh()
        await sut.refresh()
        await sut.refresh()
        #expect(!presenter.isPresenting)
        #expect(store(defaults, account: "a").value(String.self, forKey: TierModel.celebratedTierKey(account: "a")) == "analyst")
    }
}

// MARK: - TierKey tests

@Suite("TierKey")
struct TierKeyTests {

    @Test("known tiers parse from rawValue")
    func knownTierParsing() {
        #expect(TierKey(rawValue: "reader") == .reader)
        #expect(TierKey(rawValue: "analyst") == .analyst)
        #expect(TierKey(rawValue: "synthesizer") == .synthesizer)
        #expect(TierKey(rawValue: "polymath") == .polymath)
        #expect(TierKey(rawValue: "luminary") == .luminary)
    }

    @Test("unknown tier parses to .unknown, not throws")
    func unknownTierParsesToUnknown() {
        let key = TierKey(rawValue: "sage")
        if case .unknown(let raw) = key {
            #expect(raw == "sage")
        } else {
            Issue.record("Expected .unknown(\"sage\")")
        }
    }

    @Test("rawValue round-trips for known tiers")
    func rawValueRoundTrip() {
        for tier in TierKey.allCases {
            #expect(TierKey(rawValue: tier.rawValue) == tier)
        }
    }

    @Test("rawValue round-trips for unknown tier")
    func unknownRawValueRoundTrip() {
        let key = TierKey(rawValue: "oracle")
        #expect(key.rawValue == "oracle")
    }

    @Test("allCases does not include .unknown")
    func allCasesExcludesUnknown() {
        let hasUnknown = TierKey.allCases.contains {
            if case .unknown = $0 { return true }
            return false
        }
        #expect(!hasUnknown)
        #expect(TierKey.allCases.count == 5)
    }

    @Test("rank is ordered reader < analyst < synthesizer < polymath < luminary")
    func rankOrdering() {
        #expect(TierKey.reader.rank < TierKey.analyst.rank)
        #expect(TierKey.analyst.rank < TierKey.synthesizer.rank)
        #expect(TierKey.synthesizer.rank < TierKey.polymath.rank)
        #expect(TierKey.polymath.rank < TierKey.luminary.rank)
    }

    @Test("unknown tier rank is Int.max (never blocks known-tier comparisons)")
    func unknownRankIsMax() {
        #expect(TierKey.unknown("future").rank == Int.max)
        #expect(TierKey.luminary.rank < TierKey.unknown("future").rank)
    }

    @Test("Codable round-trip for known tier")
    func codableKnownTier() throws {
        let encoded = try JSONEncoder().encode(TierKey.synthesizer)
        let decoded = try JSONDecoder().decode(TierKey.self, from: encoded)
        #expect(decoded == .synthesizer)
    }

    @Test("unknown tier decodes to .unknown from JSON, not throws")
    func unknownTierFromJSON() throws {
        let data = Data("\"sage\"".utf8)
        let decoded = try JSONDecoder().decode(TierKey.self, from: data)
        #expect(decoded == .unknown("sage"))
    }

    @Test("parse is case-insensitive")
    func caseInsensitiveParsing() {
        #expect(TierKey(rawValue: "ANALYST") == .analyst)
        #expect(TierKey(rawValue: "Synthesizer") == .synthesizer)
        #expect(TierKey(rawValue: "LUMINARY") == .luminary)
    }
}

// MARK: - TierState decoding tests

@Suite("TierState tolerant decoding")
struct TierStateDecodingTests {

    @Test("decodes the deployed flat body")
    func decodesDeployedBody() throws {
        let resp = try JSONCoding.decoder.decode(TierResponse.self, from: deployedAnalystBody)
        #expect(resp.tier.currentTier == .analyst)
        #expect(resp.tier.nextTier?.name == .synthesizer)
        #expect(resp.tier.nextTier?.loopsPercent == 31)
        #expect(resp.tier.tiers?.count == 1)
    }

    @Test("decodes unknown tier to .unknown, not throws")
    func unknownTierDecodesGracefully() throws {
        let json = Data(#"{"currentTier":"oracle","nextTier":null,"tiers":[]}"#.utf8)
        let resp = try JSONCoding.decoder.decode(TierResponse.self, from: json)
        #expect(resp.tier.currentTier == .unknown("oracle"))
        #expect(resp.tier.isTopTier)
    }

    @Test("a nextTier this client cannot read is unknown, not the top tier")
    func unreadableNextTierIsUnknown() throws {
        // The pre-W2 cache shape stored `nextTier` as a bare string.
        let json = Data(#"{"tier":{"currentTier":"analyst","nextTier":"synthesizer","overallProgress":0.62}}"#.utf8)
        let resp = try JSONCoding.decoder.decode(TierResponse.self, from: json)
        #expect(resp.tier.currentTier == .analyst)
        #expect(resp.tier.nextTier == nil)
        #expect(!resp.tier.isTopTier)
    }

    @Test("tolerates unknown future fields without throwing")
    func toleratesUnknownFields() throws {
        let json = Data(#"{"currentTier":"analyst","nextTier":null,"futureField":"value","anotherNew":42}"#.utf8)
        let resp = try JSONCoding.decoder.decode(TierResponse.self, from: json)
        #expect(resp.tier.currentTier == .analyst)
    }
}
