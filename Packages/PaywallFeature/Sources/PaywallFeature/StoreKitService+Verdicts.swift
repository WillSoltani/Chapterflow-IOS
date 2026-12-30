import Foundation
import StoreKit
import CoreKit

// MARK: - Value-typed transaction seam

/// The ownership of a StoreKit transaction, as a value the family check can read.
public enum StoreKitOwnership: Sendable, Equatable {
    case purchased
    case familyShared
    case other(String)

    init(_ ownershipType: Transaction.OwnershipType) {
        switch ownershipType {
        case .purchased: self = .purchased
        case .familyShared: self = .familyShared
        default: self = .other(ownershipType.rawValue)
        }
    }
}

/// The fields of a verified StoreKit `Transaction` the verify path decides on.
/// `Transaction` has no public initializer, so tests build this instead.
struct StoreKitTransactionSnapshot: Sendable, Equatable {
    let transactionID: UInt64
    let originalTransactionID: UInt64
    let productID: String
    let ownership: StoreKitOwnership
    let expirationDate: Date?
    let jwsRepresentation: String
}

/// A verified transaction plus the one way to finish it.
struct StoreKitTransactionCandidate: Sendable {
    let snapshot: StoreKitTransactionSnapshot
    let finish: @Sendable () async -> Void
}

/// One element StoreKit reported for a configured product.
enum StoreKitCandidateResult: Sendable {
    case verified(StoreKitTransactionCandidate)
    case unverified(productID: String)
}

/// Whether a verify pass may re-post a remembered rejection.
enum StoreKitVerifyMode: Sendable, Equatable {
    /// `Transaction.updates`, `verifyCurrentEntitlements`, `EntitlementService.refresh`:
    /// never re-post a transaction held in the rejection memory.
    case automatic
    /// An explicit Purchase or Restore: post once even when remembered.
    case explicit
}

/// The decision for one verified transaction.
enum StoreKitCandidateVerdict: Sendable, Equatable {
    case accepted(AppleVerifyReply)
    case rejected(PermanentRejectionReason)
    case skipped(PermanentRejectionReason)
}

// MARK: - Verify, classify, remember

extension StoreKitService {

    static func candidate(from result: VerificationResult<Transaction>) -> StoreKitCandidateResult {
        switch result {
        case .verified(let transaction):
            return .verified(StoreKitTransactionCandidate(
                snapshot: StoreKitTransactionSnapshot(
                    transactionID: transaction.id,
                    originalTransactionID: transaction.originalID,
                    productID: transaction.productID,
                    ownership: StoreKitOwnership(transaction.ownershipType),
                    expirationDate: transaction.expirationDate,
                    jwsRepresentation: result.jwsRepresentation
                ),
                finish: { await transaction.finish() }
            ))
        case .unverified(let transaction, _):
            return .unverified(productID: transaction.productID)
        }
    }

    /// Verify-then-finish for one verified transaction, with the family-sharing
    /// short-circuit and the account's rejection memory.
    ///
    /// - A family-shared transaction is never posted: it is recorded and rejected
    ///   (CL-118; the backend answers `400 family_shared_not_supported`).
    /// - On an automatic pass a remembered transaction is skipped: no POST, no finish.
    /// - A `2xx` is the server's verdict: the transaction is finished once and the
    ///   memory forgets it. A permanent failure is recorded, never finished.
    /// - Transient and account-state failures are rethrown, never remembered.
    func verify(
        _ candidate: StoreKitTransactionCandidate,
        mode: StoreKitVerifyMode
    ) async throws -> StoreKitCandidateVerdict {
        let snapshot = candidate.snapshot
        let memory = await rejectionMemory
        if snapshot.ownership == .familyShared {
            await memory.record(PermanentRejection(
                originalTransactionID: snapshot.originalTransactionID,
                productID: snapshot.productID,
                reason: .familySharingUnsupported,
                serverCode: nil,
                recordedAt: Date()
            ))
            return .rejected(.familySharingUnsupported)
        }
        if mode == .automatic,
           let prior = await memory.rejection(forOriginalTransactionID: snapshot.originalTransactionID) {
            return .skipped(prior.reason)
        }
        do {
            let reply = try await processVerifiedTransaction(
                transactionID: snapshot.transactionID,
                jwsRepresentation: snapshot.jwsRepresentation,
                finish: candidate.finish
            )
            await memory.clear(originalTransactionID: snapshot.originalTransactionID)
            return .accepted(reply)
        } catch {
            guard case .permanent(let reason) = VerifyFailureClassifier.classify(error) else { throw error }
            await memory.record(PermanentRejection(
                originalTransactionID: snapshot.originalTransactionID,
                productID: snapshot.productID,
                reason: reason,
                serverCode: (error as? AppError)?.code,
                recordedAt: Date()
            ))
            return .rejected(reason)
        }
    }

    /// One reported outcome per StoreKit element. Lifecycle errors
    /// (`StoreKitServiceError.inactive`, cancellation) are rethrown.
    func outcome(
        for candidateResult: StoreKitCandidateResult,
        mode: StoreKitVerifyMode
    ) async throws -> StoreKitTransactionOutcome {
        let candidate: StoreKitTransactionCandidate
        switch candidateResult {
        case .unverified(let productID):
            return StoreKitTransactionOutcome(productID: productID, result: .unverified)
        case .verified(let verified):
            candidate = verified
        }
        let productID = candidate.snapshot.productID
        do {
            switch try await verify(candidate, mode: mode) {
            case .accepted(let reply):
                return StoreKitTransactionOutcome(productID: productID, result: .accepted(reply))
            case .rejected(let reason):
                return StoreKitTransactionOutcome(productID: productID, result: .rejected(reason))
            case .skipped(let reason):
                return StoreKitTransactionOutcome(productID: productID, result: .skippedPreviouslyRejected(reason))
            }
        } catch where error.isCancellation {
            throw CancellationError()
        } catch StoreKitServiceError.inactive {
            throw StoreKitServiceError.inactive
        } catch {
            let code = (error as? AppError)?.code ?? "unknown"
            if VerifyFailureClassifier.classify(error) == .neither {
                return StoreKitTransactionOutcome(productID: productID, result: .accountStateFailure(code: code))
            }
            return StoreKitTransactionOutcome(productID: productID, result: .transientFailure(code: code))
        }
    }

    /// Verifies every `currentEntitlements` element for an automatic or explicit pass.
    ///
    /// StoreKit keeps an expired transaction in that list only during Apple's
    /// billing grace period. The server reads a posted expired transaction as the
    /// end of the subscription and would close the grace early, so it is never
    /// posted: the grace itself reaches the server through Apple's notification.
    func outcomes(
        for candidates: [StoreKitCandidateResult],
        mode: StoreKitVerifyMode,
        generation: Int
    ) async throws -> [StoreKitTransactionOutcome] {
        var outcomes: [StoreKitTransactionOutcome] = []
        for candidate in candidates {
            try requireActive(generation: generation)
            if case .verified(let verified) = candidate,
               let expiration = verified.snapshot.expirationDate, expiration <= Date() {
                outcomes.append(StoreKitTransactionOutcome(
                    productID: verified.snapshot.productID,
                    result: .transientFailure(code: "transaction_expired")
                ))
                continue
            }
            outcomes.append(try await outcome(for: candidate, mode: mode))
        }
        return outcomes
    }

    /// The verified and unverified `Transaction.currentEntitlements` elements for
    /// the configured products (or the test seam's elements).
    func currentEntitlementCandidates() async -> [StoreKitCandidateResult] {
        if let currentEntitlementsOperation {
            return await currentEntitlementsOperation()
        }
        var candidates: [StoreKitCandidateResult] = []
        for await result in Transaction.currentEntitlements {
            guard config.allProductIDs.contains(result.unsafePayloadValue.productID) else { continue }
            candidates.append(Self.candidate(from: result))
        }
        return candidates
    }

    /// Shared tail of `purchase(_:)` and `purchaseWithWinBack(productID:offerID:)`.
    func completePurchase(
        _ result: Product.PurchaseResult,
        label: StaticString
    ) async throws -> PurchaseResult {
        switch result {
        case .success(let verificationResult):
            if case .unverified(_, let error) = verificationResult {
                log.warning("\(label) returned unverified transaction — not granting PRO")
                throw StoreKitServiceError.unverified(error)
            }
            guard case .verified(let candidate) = Self.candidate(from: verificationResult) else {
                throw StoreKitServiceError.inactive
            }
            switch try await verify(candidate, mode: .explicit) {
            case .accepted(let reply):
                return .purchased(reply)
            case .rejected(let reason), .skipped(let reason):
                throw StoreKitServiceError.rejected(reason)
            }
        case .pending:
            log.info("\(label) is pending (Ask-to-Buy or SCA)")
            return .pending
        case .userCancelled:
            return .userCancelled
        @unknown default:
            return .userCancelled
        }
    }

    /// Logs a pass by category counts only (no transaction ids, AGENTS.md §12).
    func logOutcomes(_ outcomes: [StoreKitTransactionOutcome], pass: StaticString) {
        var counts: [String: Int] = [:]
        for outcome in outcomes {
            let key: String
            switch outcome.result {
            case .accepted: key = "accepted"
            case .rejected: key = "rejected"
            case .skippedPreviouslyRejected: key = "skipped_rejected"
            case .transientFailure: key = "transient"
            case .accountStateFailure: key = "account_state"
            case .unverified: key = "unverified"
            }
            counts[key, default: 0] += 1
        }
        guard !counts.isEmpty else { return }
        let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        log.info("\(pass): \(summary)")
    }
}

// MARK: - Restore result

extension RestoreResult {
    /// The single restore outcome for an explicit pass over every entitling
    /// transaction StoreKit reported after `AppStore.sync()`.
    ///
    /// Precedence: any server-accepted transaction is *restored*; otherwise any
    /// transient, account-state or locally unverified one is *found but not
    /// confirmed* (a retry may help); otherwise every one was permanently
    /// rejected and the user *needs help*. No element at all is *nothing to restore*.
    init(outcomes: [StoreKitTransactionOutcome]) {
        let replies = outcomes.compactMap { outcome -> AppleVerifyReply? in
            if case .accepted(let reply) = outcome.result { return reply }
            return nil
        }
        if outcomes.isEmpty {
            self = .nothingToRestore
        } else if !replies.isEmpty {
            self = .restored(replies)
        } else if let reason = Self.firstRejection(in: outcomes),
                  !outcomes.contains(where: Self.isRetryable) {
            self = .needsHelp(reason)
        } else {
            self = .foundButNotConfirmed
        }
    }

    private static func isRetryable(_ outcome: StoreKitTransactionOutcome) -> Bool {
        switch outcome.result {
        case .transientFailure, .accountStateFailure, .unverified: return true
        case .accepted, .rejected, .skippedPreviouslyRejected: return false
        }
    }

    private static func firstRejection(in outcomes: [StoreKitTransactionOutcome]) -> PermanentRejectionReason? {
        for outcome in outcomes {
            switch outcome.result {
            case .rejected(let reason), .skippedPreviouslyRejected(let reason): return reason
            default: continue
            }
        }
        return nil
    }
}
