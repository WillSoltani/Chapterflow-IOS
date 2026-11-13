import CoreKit
import Foundation
import Models
import Networking
import os
import OSLog
import Persistence
import StoreKit
import Testing
@testable import PaywallFeature

// StoreKit 18.4+ adds `SubscriptionStatus` as a typealias — disambiguate.
private typealias SubscriptionStatus = PaywallFeature.SubscriptionStatus

/// A cancelled billing request is cancellation, never a failure (V4-02, the
/// CR2-networking-auth-core-11 remainder; W6-ACCOUNT-PRIVACY invariants 1-3).
///
/// `URLSession` reports a cancelled task as `URLError(.cancelled)` (or the
/// `NSError` it bridges from), not `CancellationError`. Every case runs over the
/// three shapes, in the style of `QuizCancellationTests`.
///
/// - VerifyFailureClassifier.swift:109 classifies a wrapped cancellation
///   `.neither`; non-cancellation failures keep today's classes.
/// - StoreKitService+Verdicts.swift:155 still rethrows cancellation (as
///   `CancellationError`), so no verdict is recorded for it.
/// - EntitlementService.swift:339/:352/:394: a cancelled refresh never changes
///   the entitlement. Their general branch only logs, so the entitlement alone
///   cannot tell the two branches apart; what does is the failure line each one
///   writes to the unified log. The case runs in its own process (an exit test),
///   reads that process's log through `OSLogStore`, and checks — against a
///   positive control in the same process — that a cancellation wrote no
///   failure line.
/// - StoreKitService+Status.swift: the group-status read sits behind
///   `Product.products(for:)`, which has no injectable seam; its catch lives in
///   `readSubscriptionGroupStatuses(_:)`, which `currentSubscriptionStatus()`
///   calls, and a cancelled read there rethrows `CancellationError` instead of
///   being reported as a failed read.
@Suite("Wrapped cancellation is silent in Paywall (V4-02)")
struct WrappedCancellationTests {

    /// The three shapes a cancelled request arrives in.
    enum Shape: String, CaseIterable, Sendable {
        case cancellationError, urlErrorCancelled, bridgedNSError

        var error: any Error {
            switch self {
            case .cancellationError: CancellationError()
            case .urlErrorCancelled: URLError(.cancelled)
            case .bridgedNSError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            }
        }
    }

    // MARK: - VerifyFailureClassifier :109

    @Test("a wrapped cancellation is classified .neither", arguments: Shape.allCases)
    func wrappedCancellationIsNeither(_ shape: Shape) {
        #expect(VerifyFailureClassifier.classify(shape.error) == .neither)
    }

    @Test("non-cancellation failures keep their classification")
    func nonCancellationKeepsItsClass() {
        #expect(VerifyFailureClassifier.classify(URLError(.timedOut)) == .transient)
        #expect(VerifyFailureClassifier.classify(URLError(.notConnectedToInternet)) == .transient)
        #expect(VerifyFailureClassifier.classify(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)) == .transient)
        #expect(VerifyFailureClassifier.classify(AppError.offline) == .transient)
        #expect(VerifyFailureClassifier.classify(AppError.unauthenticated) == .neither)
        #expect(VerifyFailureClassifier.classify(StoreKitServiceError.inactive) == .neither)
    }

    // MARK: - StoreKitService+Verdicts :155

    @Test("a cancelled verify rethrows cancellation and records no verdict", arguments: Shape.allCases)
    @MainActor
    func verdictRethrowsWrappedCancellation(_ shape: Shape) async throws {
        let memory = PermanentRejectionStore(store: KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard))
        let service = StoreKitService(
            apiClient: CancellingAPIClient(shape: shape),
            config: StoreKitConfig(monthlyProductID: "com.chapterflow.pro.monthly", annualProductID: "com.chapterflow.pro.annual"),
            accountBinding: nil,
            verificationOperation: nil,
            currentEntitlementsOperation: { [] },
            appStoreSyncOperation: {},
            rejectionMemory: memory,
            listenerOperation: {},
            automaticallyStarts: true
        )
        let finishes = FinishCounter()
        do {
            let outcome = try await service.outcome(
                for: verifiedCandidate(transactionID: 900, finishes: finishes),
                mode: .automatic
            )
            Issue.record("a cancelled verify must rethrow, not answer \(outcome.result)")
        } catch {
            #expect(error is CancellationError, "rethrown as CancellationError, got \(error)")
        }
        #expect(memory.rejections.isEmpty, "a cancellation is never remembered as a rejection")
        #expect(await finishes.calls == 0, "a cancelled verify finishes nothing")
        await service.stop()
    }

    // MARK: - StoreKitService+Status (the subscription-group status read)

    @Test("a cancelled group-status read rethrows cancellation, never a failed read", arguments: Shape.allCases)
    @MainActor
    func groupStatusReadRethrowsWrappedCancellation(_ shape: Shape) async throws {
        let service = StoreKitService(
            apiClient: CancellingAPIClient(shape: shape),
            config: StoreKitConfig(monthlyProductID: "com.chapterflow.pro.monthly", annualProductID: "com.chapterflow.pro.annual"),
            accountBinding: nil,
            verificationOperation: nil,
            currentEntitlementsOperation: { [] },
            appStoreSyncOperation: {},
            rejectionMemory: PermanentRejectionStore(
                store: KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
            ),
            listenerOperation: {},
            automaticallyStarts: false
        )
        let cancelled: @Sendable () async throws -> Void = { throw shape.error }
        let timedOut: @Sendable () async throws -> Void = { throw URLError(.timedOut) }
        let answered: @Sendable () async throws -> Void = {}
        do {
            let failed = try await service.readSubscriptionGroupStatuses(cancelled)
            Issue.record("a cancelled read must rethrow, not answer failed=\(failed)")
        } catch {
            #expect(error is CancellationError, "rethrown as CancellationError, got \(error)")
        }
        // Control: a real failure is a failed read, and a read that returns is not.
        #expect(try await service.readSubscriptionGroupStatuses(timedOut))
        #expect(try await service.readSubscriptionGroupStatuses(answered) == false)
        await service.stop()
    }

    // MARK: - EntitlementService :339, :352, :394 (in their own process)

    @Test("a cancelled refresh keeps the entitlement and takes no failure branch", arguments: EntitlementCancellationProbe.Site.allCases)
    func wrappedCancellationKeepsEntitlement(_ site: EntitlementCancellationProbe.Site) async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) { [site] in
            exit(await EntitlementCancellationProbe.run(site))
        }
        Self.report(result)
    }

    private static func report(_ result: ExitTest.Result?) {
        guard let result, result.exitStatus != .exitCode(EXIT_SUCCESS) else { return }
        Issue.record("probe said: \(String(bytes: result.standardErrorContent, encoding: .utf8) ?? "")")
    }
}

// MARK: - The EntitlementService probe (runs inside an exit test's process)

enum EntitlementCancellationProbe {
    enum Site: String, Codable, CaseIterable, Sendable {
        case backendFetch, storeKitStatus, appleVerify

        /// The line the site's general (failure) branch writes.
        var failureLine: String {
            switch self {
            case .backendFetch: "EntitlementService: backend entitlement fetch failed"
            case .storeKitStatus: "EntitlementService: StoreKit status fetch failed"
            case .appleVerify: "EntitlementService: Apple verification reconciliation failed"
            }
        }
    }

    enum Failure: Sendable {
        case cancelled(WrappedCancellationTests.Shape)
        case offline

        var error: any Error {
            switch self {
            case .cancelled(let shape): shape.error
            case .offline: AppError.offline
            }
        }
    }

    static let monthly = "com.chapterflow.pro.monthly"
    private static let marker = Logger(subsystem: "com.chapterflow.ios", category: "w6-wrapped-cancellation-probe")

    /// 0 when every shape kept the entitlement and wrote no failure line while
    /// the control (a real failure) did; otherwise a code with the reason on stderr.
    @MainActor
    static func run(_ site: Site) async -> Int32 {
        let start = Date().addingTimeInterval(-1)
        for shape in WrappedCancellationTests.Shape.allCases {
            let kept = await scenario(site, failing: .cancelled(shape))
            guard kept else { return fail(3, "\(site) \(shape): the cancelled refresh changed the entitlement") }
        }
        marker.warning("W6-PROBE-SHAPES-DONE")
        _ = await scenario(site, failing: .offline)
        marker.warning("W6-PROBE-CONTROL-DONE")

        guard let messages = readOwnLog(since: start, until: "W6-PROBE-CONTROL-DONE") else {
            return fail(4, "the process log never showed the control marker")
        }
        guard let split = messages.firstIndex(of: "W6-PROBE-SHAPES-DONE") else {
            return fail(4, "the process log never showed the shapes marker")
        }
        let duringShapes = messages[..<split].filter { $0.contains(site.failureLine) }.count
        let duringControl = messages[split...].filter { $0.contains(site.failureLine) }.count
        guard duringControl >= 1 else {
            return fail(2, "control: a real failure wrote no '\(site.failureLine)' line, so the log reader proves nothing")
        }
        guard duringShapes == 0 else {
            return fail(1, "a cancellation took the failure branch \(duringShapes) time(s): '\(site.failureLine)'")
        }
        return EXIT_SUCCESS
    }

    /// Refreshes once to establish the prior state, makes the site fail with
    /// `failing`, refreshes again, and says whether the entitlement is unchanged.
    @MainActor
    private static func scenario(_ site: Site, failing: Failure) async -> Bool {
        let api = SwitchingEntitlementClient(plan: site == .appleVerify ? .free : .pro)
        let storeKit = SwitchingStoreKitService(
            status: site == .appleVerify
                ? .subscribed(productID: monthly, expirationDate: Date().addingTimeInterval(30 * 86_400))
                : .notSubscribed
        )
        let service = EntitlementService(
            storeKitService: storeKit,
            apiClient: api,
            storeKitConfig: StoreKitConfig(monthlyProductID: monthly, annualProductID: "com.chapterflow.pro.annual"),
            store: KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
        )
        await service.refresh()
        let before = snapshot(service)
        switch site {
        case .backendFetch: api.failure.set(failing)
        case .storeKitStatus: storeKit.statusFailure.set(failing)
        case .appleVerify: storeKit.verifyFailure.set(failing)
        }
        await service.refresh()
        return snapshot(service) == before
    }

    @MainActor
    private static func snapshot(_ service: EntitlementService) -> String {
        "\(service.isPro)|\(service.planAuthority)|\(String(describing: service.proSource))"
    }

    /// This process's log messages since `start`, once `marker` is visible.
    private static func readOwnLog(since start: Date, until marker: String) -> [String]? {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return nil }
        for _ in 0..<60 {
            if let entries = try? store.getEntries(at: store.position(date: start)) {
                let messages = entries.compactMap { ($0 as? OSLogEntryLog)?.composedMessage }
                if messages.contains(marker) { return messages }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return nil
    }

    private static func fail(_ code: Int32, _ reason: String) -> Int32 {
        FileHandle.standardError.write(Data((reason + "\n").utf8))
        return code
    }
}

// MARK: - Doubles

/// Throws the shape for every request.
private struct CancellingAPIClient: APIClientProtocol {
    let shape: WrappedCancellationTests.Shape

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw shape.error
    }
}

private final class FailureBox: @unchecked Sendable {
    // concurrency-invariant: every access goes through `lock`.
    private let lock = NSLock()
    private var stored: EntitlementCancellationProbe.Failure?
    var value: EntitlementCancellationProbe.Failure? { lock.withLock { stored } }
    func set(_ failure: EntitlementCancellationProbe.Failure?) { lock.withLock { stored = failure } }
}

/// Answers `GET /book/me/entitlements` with one plan until told to fail.
private struct SwitchingEntitlementClient: APIClientProtocol {
    let plan: Entitlement.Plan
    let failure = FailureBox()

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if let failure = failure.value { throw failure.error }
        let entitlement = Entitlement(
            plan: plan,
            proStatus: plan == .pro ? "active" : nil,
            proSource: plan == .pro ? "stripe" : nil,
            freeBookSlots: 0,
            unlockedBookIds: [],
            unlockedBooksCount: 0,
            remainingFreeStarts: 0,
            currentPeriodEnd: nil,
            cancelAtPeriodEnd: nil,
            licenseKey: nil,
            licenseExpiresAt: nil
        )
        guard let response = EntitlementResponse(entitlement: entitlement, paywall: nil) as? T else {
            throw AppError.notFound
        }
        return response
    }
}

/// A StoreKit service whose status read and reconciliation verify can be made to fail.
private actor SwitchingStoreKitService: StoreKitServicing {
    nonisolated let entitlementChanges: AsyncStream<Void>
    nonisolated let statusFailure = FailureBox()
    nonisolated let verifyFailure = FailureBox()
    private let status: SubscriptionStatus

    init(status: SubscriptionStatus) {
        self.status = status
        self.entitlementChanges = AsyncStream { _ in }
    }

    func loadProducts() async throws -> [Product] { [] }
    func purchase(_ product: Product) async throws -> PurchaseResult { .userCancelled }
    func restorePurchases() async throws -> RestoreResult { .nothingToRestore }
    func verifyCurrentEntitlements() async throws -> [StoreKitTransactionOutcome] {
        if let failure = verifyFailure.value { throw failure.error }
        return []
    }
    func currentSubscriptionStatus() async throws -> SubscriptionStatus {
        if let failure = statusFailure.value { throw failure.error }
        return status
    }
    func currentTransactionID() async -> UInt64? { nil }
}
