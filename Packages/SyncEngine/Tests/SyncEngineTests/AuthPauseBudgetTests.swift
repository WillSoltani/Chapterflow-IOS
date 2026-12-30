import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// W4-SESSION-NETWORK red-team I (WRITE401 Invariant 11) and the SyncEngine half
// of DEGRADED (CL-010, Invariant 12): a pause on the sign-in spends no attempt,
// so pauses can never walk a queued write into quarantine.
@Suite("Auth pause budget", .serialized)
struct AuthPauseBudgetTests {
    @Test("nine drain passes that each end in .unauthenticated leave attemptCount 0 and the row not quarantined; the pause code is sync.failure.authentication")
    @MainActor
    func authPausesSpendNoAttempts() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "paused", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        insertBudgetCursor(id: "behind", bookID: "book-2", createdAt: Date(timeIntervalSince1970: 2_000), in: context)
        try context.save()
        let client = BudgetAlwaysThrowingClient(.unauthenticated)
        let engine = SyncEngine(apiClient: client, container: container)

        for _ in 0..<9 {
            await engine.drainAndWait(userId: "account-a")
        }

        let row = try #require(fetchBudgetRow("paused", from: context))
        #expect(row.attemptCount == 0)
        #expect(row.status == .failed)
        #expect(row.status != .quarantined)
        #expect(row.lastError == "sync.failure.authentication")
        #expect(row.lastError == MutationFailureCode.authentication.rawValue)
        #expect(await engine.quarantinedMutationCount(userId: "account-a") == 0)
        // The drain still stops at the paused row: the later row never dispatched.
        let behind = try #require(fetchBudgetRow("behind", from: context))
        #expect(behind.status == .pending)
        #expect(behind.attemptCount == 0)
        #expect(await client.callCount == 9)
    }

    @Test("reauth_required pauses the same way")
    @MainActor
    func reauthPausesSpendNoAttempts() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "reauth", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        try context.save()
        let engine = SyncEngine(apiClient: BudgetAlwaysThrowingClient(.reauthRequired), container: container)

        for _ in 0..<9 {
            await engine.drainAndWait(userId: "account-a")
        }

        let row = try #require(fetchBudgetRow("reauth", from: context))
        #expect(row.attemptCount == 0)
        #expect(row.status == .failed)
        #expect(row.lastError == MutationFailureCode.authentication.rawValue)
    }

    @Test("a local-auth failure pauses the drain with its own closed code, no attempt spent and no in-pass retry")
    @MainActor
    func localAuthPausesSpendNoAttempts() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "degraded", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        insertBudgetCursor(id: "held", bookID: "book-2", createdAt: Date(timeIntervalSince1970: 2_000), in: context)
        try context.save()
        let client = BudgetAlwaysThrowingClient(.localAuthUnavailable)
        let engine = SyncEngine(apiClient: client, container: container)

        for _ in 0..<9 {
            await engine.drainAndWait(userId: "account-a")
        }

        let row = try #require(fetchBudgetRow("degraded", from: context))
        #expect(row.attemptCount == 0)
        #expect(row.status == .failed)
        #expect(row.lastError == "sync.failure.local_auth_unavailable")
        #expect(row.lastError != MutationFailureCode.unknown.rawValue)
        #expect(await engine.quarantinedMutationCount(userId: "account-a") == 0)
        let held = try #require(fetchBudgetRow("held", from: context))
        #expect(held.status == .pending)
        // One call per pass: a pause is not retried inside the pass.
        #expect(await client.callCount == 9)
    }

    @Test("a non-pause failure still spends an attempt and quarantines at the ceiling")
    @MainActor
    func ordinaryFailuresStillSpendAttempts() async throws {
        let (container, context) = try makeBudgetContext()
        insertBudgetCursor(id: "refused", bookID: "book-1", createdAt: Date(timeIntervalSince1970: 1_000), in: context)
        try context.save()
        let engine = SyncEngine(apiClient: BudgetAlwaysThrowingClient(.invalidInput("no")), container: container)

        for _ in 0..<SyncStore.defaultTerminalRetryCeiling {
            await engine.drainAndWait(userId: "account-a")
        }

        let row = try #require(fetchBudgetRow("refused", from: context))
        #expect(row.status == .quarantined)
        #expect(row.attemptCount == SyncStore.defaultTerminalRetryCeiling)
    }

    @Test("every 429 is recorded alike; only a burst is sent again inside the pass")
    func rateLimitScopes() {
        let scopes: [AppError.RateLimitScope] = [.burst, .daily, .quizAttempts, .freeBookReview]
        for scope in scopes {
            let error = AppError.rateLimited(retryAfter: nil, scope: scope)
            #expect(MutationFailureCode(error: error) == .rateLimited)
            #expect(MutationFailureCode(error: error).isPassWide)
            #expect(SyncEngine.isRetryableDispatchFailure(error) == (scope == .burst))
        }
    }

    @Test("MutationFailureCode classifies the new failures without falling to unknown")
    func failureCodes() {
        #expect(MutationFailureCode(error: AppError.localAuthUnavailable) == .localAuthUnavailable)
        #expect(MutationFailureCode(error: SnapshotDispatchDeadlineExceeded()) == .deadlineExceeded)
        #expect(MutationFailureCode.deadlineExceeded.rawValue == "sync.failure.deadline_exceeded")
        #expect(MutationFailureCode(error: AppError.server(code: "throttled", message: "busy", requestId: "r")) == .server)
        #expect(MutationFailureCode(error: AppError.server(code: "local_auth_unavailable", message: "m", requestId: "req-1")) == .server)
    }
}
