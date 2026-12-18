import Foundation
import StoreKit
import Synchronization
import CoreKit
import Networking
import Models

// MARK: - StoreKitService

/// Thread-safe StoreKit 2 service built as a Swift actor.
///
/// Responsibilities:
/// - Load products from App Store (`Product.products(for:)`).
/// - Drive the purchase flow (`product.purchase(options:)`), handling all
///   `Product.PurchaseResult` cases.
/// - **Verify-then-finish:** POST the signed transaction JWS to the backend
///   via `POST /book/me/billing/apple/verify` and call `transaction.finish()`
///   **only after** the backend acknowledges success. An unverified StoreKit
///   transaction is rejected and never grants PRO.
/// - Maintain a long-lived `Transaction.updates` listener that processes
///   background renewals, refunds, and revocations through the same
///   verify-then-finish path.
/// - Classify verify failures (``VerifyFailureClassifier``) and remember permanent
///   rejections per account (``PermanentRejectionStore``), so automatic paths stop
///   re-posting a transaction the server will never accept. Family-shared
///   transactions are never posted (OD-05: Family Sharing is not supported).
/// - `restorePurchases()` via `AppStore.sync()` + re-verifying current entitlements,
///   returning one ``RestoreResult``.
/// - Expose `currentSubscriptionStatus()` computed by ``StoreKitStatusResolver``
///   from `Transaction.currentEntitlements` + the subscription-group status.
public actor StoreKitService: StoreKitServicing {

    typealias ListenerOperation = @Sendable () async -> Void
    typealias VerificationOperation = @Sendable (String) async throws -> EntitlementResponse
    typealias CurrentEntitlementsOperation = @Sendable () async -> [StoreKitCandidateResult]
    typealias AppStoreSyncOperation = @Sendable () async throws -> Void

    // MARK: - Stored properties

    private let apiClient: any APIClientProtocol
    let config: StoreKitConfig
    let accountBinding: StoreKitAccountBinding?
    private let verificationOperation: VerificationOperation?
    let currentEntitlementsOperation: CurrentEntitlementsOperation?
    private let appStoreSyncOperation: AppStoreSyncOperation?
    let log = AppLog(category: .billing)

    /// The account's rejection memory: the account-scoped store `EntitlementService`
    /// hands over at construction, or an instance-local one created on first use.
    private let rejectionMemoryBox: Mutex<PermanentRejectionStore?>

    /// Long-lived listener for `Transaction.updates`. The mutex is only a task-handle
    /// lifetime box: all lifecycle decisions remain actor-isolated, while deinit can
    /// still synchronously cancel the retained task without an unsafe isolation escape.
    private let listenerTask = Mutex<Task<Void, Never>?>(nil)
    private let listenerOperation: ListenerOperation?
    private(set) var lifecycleState: StoreKitServiceLifecycleState
    private(set) var lifecycleGeneration = 0
    private var listenerStartCount = 0
    var transactionFlights: [UInt64: StoreKitTransactionFlight] = [:]
    var entitlementChangeCount = 0

    // MARK: - Entitlement change stream

    /// Fires `Void` whenever the entitlement may have changed.
    /// `nonisolated` so observers can iterate without `await`.
    public nonisolated let entitlementChanges: AsyncStream<Void>
    let entitlementContinuation: AsyncStream<Void>.Continuation

    // MARK: - Init / deinit

    public init(
        apiClient: any APIClientProtocol,
        config: StoreKitConfig,
        accountBinding: StoreKitAccountBinding? = nil
    ) {
        self.apiClient = apiClient
        self.config = config
        self.accountBinding = accountBinding
        self.verificationOperation = nil
        self.currentEntitlementsOperation = nil
        self.appStoreSyncOperation = nil
        self.rejectionMemoryBox = Mutex(nil)
        self.listenerOperation = nil
        self.lifecycleState = .active

        var continuation: AsyncStream<Void>.Continuation!
        self.entitlementChanges = AsyncStream<Void> { cont in continuation = cont }
        self.entitlementContinuation = continuation

        listenerStartCount = 1
        listenerTask.withLock { task in
            task = Self.makeProductionListener(owner: self)
        }
    }

    init(
        apiClient: any APIClientProtocol,
        config: StoreKitConfig,
        accountBinding: StoreKitAccountBinding? = nil,
        verificationOperation: VerificationOperation? = nil,
        currentEntitlementsOperation: CurrentEntitlementsOperation? = nil,
        appStoreSyncOperation: AppStoreSyncOperation? = nil,
        rejectionMemory: PermanentRejectionStore? = nil,
        listenerOperation: ListenerOperation?,
        automaticallyStarts: Bool
    ) {
        self.apiClient = apiClient
        self.config = config
        self.accountBinding = accountBinding
        self.verificationOperation = verificationOperation
        self.currentEntitlementsOperation = currentEntitlementsOperation
        self.appStoreSyncOperation = appStoreSyncOperation
        self.rejectionMemoryBox = Mutex(rejectionMemory)
        self.listenerOperation = listenerOperation
        self.lifecycleState = automaticallyStarts ? .active : .paused

        var continuation: AsyncStream<Void>.Continuation!
        self.entitlementChanges = AsyncStream<Void> { cont in continuation = cont }
        self.entitlementContinuation = continuation

        if automaticallyStarts {
            listenerStartCount = 1
            listenerTask.withLock { task in
                task = Self.makeListener(owner: self, operation: listenerOperation)
            }
        }
    }

    nonisolated deinit {
        listenerTask.withLock { task in
            task?.cancel()
            task = nil
        }
        entitlementContinuation.finish()
    }

    var lifecycleSnapshotForTesting: StoreKitServiceLifecycleSnapshot {
        StoreKitServiceLifecycleSnapshot(
            state: lifecycleState,
            listenerStartCount: listenerStartCount,
            hasListener: listenerTask.withLock { $0 != nil }
        )
    }

    var verificationFlightCountForTesting: Int { transactionFlights.count }
    var entitlementChangeCountForTesting: Int { entitlementChangeCount }

    // MARK: - Account lifetime

    public func pause() async {
        guard lifecycleState == .active else { return }
        lifecycleState = .paused
        lifecycleGeneration &+= 1
        let retainedFlights = cancelTransactionFlights()
        await cancelListener()
        await awaitTransactionFlights(retainedFlights)
    }

    public func resume() async {
        guard lifecycleState == .paused else { return }
        lifecycleState = .active
        lifecycleGeneration &+= 1
        startListener()
    }

    public func stop() async {
        guard lifecycleState != .stopped else { return }
        lifecycleState = .stopped
        lifecycleGeneration &+= 1
        let retainedFlights = cancelTransactionFlights()
        await cancelListener()
        await awaitTransactionFlights(retainedFlights)
        entitlementContinuation.finish()
    }

    // MARK: - Public API

    /// Fetches subscription products from the App Store for all configured product IDs.
    public func loadProducts() async throws -> [Product] {
        let generation = try activeGeneration()
        let ids = config.allProductIDs
        guard !ids.isEmpty else { throw StoreKitServiceError.noProductsFound }
        let products = try await Product.products(for: ids)
        try requireActive(generation: generation)
        guard !products.isEmpty else { throw StoreKitServiceError.noProductsFound }
        return products.sorted { lhs, rhs in
            lhs.id == config.annualProductID && rhs.id != config.annualProductID
        }
    }

    /// Initiates the purchase flow for `product`.
    ///
    /// - Returns: `.purchased(reply)` after the backend answered `2xx` and the
    ///   transaction was finished; `reply` is the server's verdict. Returns
    ///   `.pending` for Ask-to-Buy / SCA deferral, `.userCancelled` when dismissed.
    /// - Throws: `StoreKitServiceError.unverified` if StoreKit cannot verify the
    ///   transaction; `StoreKitServiceError.rejected` for a permanent rejection
    ///   (recorded in the rejection memory); otherwise the `AppError` from the
    ///   verify call. The transaction is NOT finished in any error path.
    public func purchase(_ product: Product) async throws -> PurchaseResult {
        let generation = try activeGeneration()
        let optionIntents = try purchaseOptionIntents()
        let result = try await performPurchase(product, optionIntents: optionIntents)
        try requireActive(generation: generation)
        return try await completePurchase(result, label: "Purchase")
    }

    /// Syncs with the App Store, then re-verifies every entitling transaction for
    /// the configured products as an explicit pass (a remembered rejection is
    /// posted once more). Returns exactly one ``RestoreResult``.
    public func restorePurchases() async throws -> RestoreResult {
        let generation = try activeGeneration()
        do {
            if let appStoreSyncOperation {
                try await appStoreSyncOperation()
            } else {
                try await AppStore.sync()
            }
        } catch StoreKitError.userCancelled {
            return .userCancelled
        }
        try requireActive(generation: generation)
        let candidates = await currentEntitlementCandidates()
        try requireActive(generation: generation)
        let outcomes = try await outcomes(for: candidates, mode: .explicit, generation: generation)
        logOutcomes(outcomes, pass: "Restore")
        return RestoreResult(outcomes: outcomes)
    }

    /// Re-verifies all currently-entitling Apple transactions with the backend,
    /// **without** calling `AppStore.sync()`. Safe to call on every foreground refresh
    /// as part of cross-platform reconciliation: an automatic pass, so a transaction
    /// in the rejection memory is skipped (never posted, never finished).
    public func verifyCurrentEntitlements() async throws -> [StoreKitTransactionOutcome] {
        let generation = try activeGeneration()
        let candidates = await currentEntitlementCandidates()
        try requireActive(generation: generation)
        let outcomes = try await outcomes(for: candidates, mode: .automatic, generation: generation)
        logOutcomes(outcomes, pass: "Current entitlements")
        return outcomes
    }

    // MARK: - Rejection memory

    /// The memory every verify pass consults.
    var rejectionMemory: PermanentRejectionStore {
        get async {
            if let memory = rejectionMemoryBox.withLock({ $0 }) { return memory }
            let instanceLocal = await PermanentRejectionStore()
            return rejectionMemoryBox.withLock { stored in
                if let stored { return stored }
                stored = instanceLocal
                return instanceLocal
            }
        }
    }

    /// Adopts the account-scoped memory; anything recorded before is carried over.
    @MainActor
    public func adoptRejectionMemory(_ memory: PermanentRejectionStore) {
        let previous = rejectionMemoryBox.withLock { stored -> PermanentRejectionStore? in
            defer { stored = memory }
            return stored
        }
        if let previous { memory.absorb(previous) }
    }

    /// Returns the UInt64 ID of the first currently-entitling verified transaction
    /// whose product ID matches the configured subscription product IDs.
    public func currentTransactionID() async -> UInt64? {
        guard lifecycleState == .active else { return nil }
        let generation = lifecycleGeneration
        for await result in Transaction.currentEntitlements {
            guard lifecycleState == .active,
                  lifecycleGeneration == generation else { return nil }
            guard case .verified(let transaction) = result,
                  config.allProductIDs.contains(transaction.productID) else { continue }
            return transaction.id
        }
        return nil
    }

    // MARK: - Private

    private static func makeListener(
        owner: StoreKitService,
        operation: ListenerOperation?
    ) -> Task<Void, Never> {
        if let operation {
            return Task { await operation() }
        }
        return makeProductionListener(owner: owner)
    }

    private static func makeProductionListener(owner: StoreKitService) -> Task<Void, Never> {
        Task { [weak owner] in
            for await verificationResult in Transaction.updates {
                guard !Task.isCancelled, let owner else { return }
                await owner.processTransactionUpdate(verificationResult)
            }
        }
    }

    private func startListener() {
        guard lifecycleState == .active,
              listenerTask.withLock({ $0 == nil }) else { return }
        listenerStartCount += 1
        let task = Self.makeListener(owner: self, operation: listenerOperation)
        listenerTask.withLock { $0 = task }
    }

    private func cancelListener() async {
        let task = listenerTask.withLock { stored -> Task<Void, Never>? in
            defer { stored = nil }
            return stored
        }
        task?.cancel()
        await task?.value
    }

    private func processTransactionUpdate(
        _ verificationResult: VerificationResult<Transaction>
    ) async {
        guard lifecycleState == .active else { return }
        guard case .verified = verificationResult else {
            log.warning("Transaction.updates: unverified transaction ignored")
            return
        }
        await processTransactionUpdate(candidate: Self.candidate(from: verificationResult))
    }

    /// The `Transaction.updates` path for one element: an automatic pass, so a
    /// remembered rejection is skipped and a family-shared transaction is recorded,
    /// never posted. Returns `nil` when the account scope was quiesced.
    @discardableResult
    func processTransactionUpdate(candidate: StoreKitCandidateResult) async -> StoreKitTransactionOutcome? {
        guard lifecycleState == .active else { return nil }
        do {
            let outcome = try await outcome(for: candidate, mode: .automatic)
            logOutcomes([outcome], pass: "Transaction.updates")
            return outcome
        } catch {
            // Account scope was quiesced while verification was in flight.
            return nil
        }
    }

    func activeGeneration() throws -> Int {
        try requireActive()
        return lifecycleGeneration
    }

    func requireActive(generation: Int? = nil) throws {
        guard lifecycleState == .active,
              generation.map({ $0 == lifecycleGeneration }) ?? true else {
            throw StoreKitServiceError.inactive
        }
    }

    /// POSTs the signed transaction and returns the server's verdict.
    ///
    /// Decodes the narrow ``AppleVerifyReply`` the deployed builder emits
    /// (`apple-verify-service-core.ts:68-77`, `:384-395`), never the full
    /// `EntitlementResponse`, whose four count keys this route never sends (CL-004).
    func verifyWithBackend(jwsRepresentation: String) async throws -> AppleVerifyReply {
        if let verificationOperation {
            return AppleVerifyReply(
                verificationSeamResponse: try await verificationOperation(jwsRepresentation)
            )
        }

        let endpoint = try Endpoints.verifyApplePurchase(
            jwsRepresentation: jwsRepresentation
        )
        return try await apiClient.send(endpoint)
    }
}
