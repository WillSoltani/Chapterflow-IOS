import Foundation
import CoreKit
import Networking
import Persistence
@testable import PaywallFeature

// Shared support for the W2-PAYWALL stage-1 verdict suites (AppleVerifyContractTests,
// PermanentRejectionMemoryTests, FamilySharedTransactionTests, restore results).

/// The verify route path every suite counts POSTs against.
let appleVerifyPath = "/book/me/billing/apple/verify"

/// The canonical (OD-05) products the suites configure.
let verdictTestConfig = StoreKitConfig(
    monthlyProductID: "com.chapterflow.pro.monthly",
    annualProductID: "com.chapterflow.pro.annual"
)

/// Deployed `2xx` bodies of `POST /book/me/billing/apple/verify`, copied from what the
/// deployed builder emits: `~/cf-wt/backend-ref` @ `ef6f6a7ee`,
/// `app/app/api/book/_lib/apple-verify-service-core.ts:68-77` (`AppleVerificationResponse`)
/// and `:384-395` (the returned object; `proSource`/`currentPeriodEnd` omitted when
/// undefined, fallbacks at `:377-383`). Never the registry `apple-verify.post`
/// `responseBody`, which the builder does not produce.
enum DeployedAppleVerifyBodies {
    /// `transactionState: "active"`, record present (`:384-395`; `proSource` falls back to "apple").
    static let active = #"{"transactionState":"active","entitlement":{"plan":"PRO","proStatus":"active","proSource":"apple","currentPeriodEnd":"2026-10-26T12:00:00.000Z","cancelAtPeriodEnd":false}}"#
    /// Expired, no entitlement record: every fallback (`:377-395`), no `proSource`/`currentPeriodEnd`.
    static let expiredFallback = #"{"transactionState":"expired","entitlement":{"plan":"FREE","proStatus":"inactive","cancelAtPeriodEnd":false}}"#
    /// Revoked, no entitlement record: `proStatus` falls back to "canceled" (`:378-383`).
    static let revokedFallback = #"{"transactionState":"revoked","entitlement":{"plan":"FREE","proStatus":"canceled","cancelAtPeriodEnd":false}}"#
    /// Expired with the record the apple-only close writes (`:347-360`:
    /// `cancelAtPeriodEnd: true` and a `currentPeriodEnd`).
    static let expiredClosedRecord = #"{"transactionState":"expired","entitlement":{"plan":"FREE","proStatus":"inactive","currentPeriodEnd":"2026-09-26T12:00:00.000Z","cancelAtPeriodEnd":true}}"#
    /// Expired Apple transaction on an account that keeps Stripe Pro
    /// (`guard: "apple_only"`, `:356-358`): the entitlement is the whole account's.
    static let expiredKeepsStripePro = #"{"transactionState":"expired","entitlement":{"plan":"PRO","proStatus":"active","proSource":"stripe","currentPeriodEnd":"2026-12-01T00:00:00.000Z","cancelAtPeriodEnd":false}}"#

    static let all: [String] = [active, expiredFallback, revokedFallback, expiredClosedRecord, expiredKeepsStripePro]
}

/// Counts `finish()` calls.
actor FinishCounter {
    private(set) var calls = 0
    func bump() { calls += 1 }
}

/// A StoreKit `currentEntitlements` source the test can change between passes.
actor CandidateSource {
    private var candidates: [StoreKitCandidateResult]
    init(_ candidates: [StoreKitCandidateResult] = []) { self.candidates = candidates }
    func set(_ candidates: [StoreKitCandidateResult]) { self.candidates = candidates }
    func current() -> [StoreKitCandidateResult] { candidates }
}

func verifiedCandidate(
    transactionID: UInt64,
    originalTransactionID: UInt64? = nil,
    productID: String = "com.chapterflow.pro.monthly",
    ownership: StoreKitOwnership = .purchased,
    finishes: FinishCounter
) -> StoreKitCandidateResult {
    .verified(StoreKitTransactionCandidate(
        snapshot: StoreKitTransactionSnapshot(
            transactionID: transactionID,
            originalTransactionID: originalTransactionID ?? transactionID,
            productID: productID,
            ownership: ownership,
            jwsRepresentation: "test-header.test-payload-\(transactionID).test-signature"
        ),
        finish: { await finishes.bump() }
    ))
}

func makeVerdictService(
    api: MockAPIClient,
    source: CandidateSource = CandidateSource(),
    sync: StoreKitService.AppStoreSyncOperation? = { },
    memory: PermanentRejectionStore? = nil
) -> StoreKitService {
    StoreKitService(
        apiClient: api,
        config: verdictTestConfig,
        accountBinding: nil,
        verificationOperation: nil,
        currentEntitlementsOperation: { await source.current() },
        appStoreSyncOperation: sync,
        rejectionMemory: memory,
        listenerOperation: {},
        automaticallyStarts: true
    )
}

func verifyPostCount(_ api: MockAPIClient) async -> Int {
    await api.recordedEndpoints.filter { $0.path == appleVerifyPath }.count
}

func stubVerify(_ api: MockAPIClient, body: String) async {
    await api.setStub(.success(Data(body.utf8)), for: appleVerifyPath)
}

func stubVerify(_ api: MockAPIClient, failure: AppError) async {
    await api.setStub(.failure(failure), for: appleVerifyPath)
}

func serverError(_ code: String) -> AppError {
    .server(code: code, message: "", requestId: nil)
}

/// An isolated defaults suite standing in for the device's app-group defaults, with
/// one account-scoped `KeyValueStore` per account prefix (as `SessionPresentationStores`
/// builds them: `account.<namespace>.`).
final class AccountDefaultsFixture {
    let suiteName = "cf.paywall.rejection-tests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: suiteName) ?? UserDefaults()
    }

    func store(account: String) -> KeyValueStore {
        KeyValueStore(defaults: defaults, keyPrefix: "account.\(account).")
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }
}
