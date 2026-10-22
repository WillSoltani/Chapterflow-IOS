import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
@testable import SyncEngine

// Shared by AuthPauseBudgetTests and SnapshotDeadlineTests (W4-SESSION-NETWORK).

/// A fresh in-memory journal per test, so suites never share rows.
@MainActor
func makeBudgetContext() throws -> (ModelContainer, ModelContext) {
    let schema = Schema(PersistenceSchemaV7.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelStoreOpener.open(for: schema, configurations: configuration)
    return (container, container.mainContext)
}

@MainActor
func fetchBudgetRow(_ mutationID: String, from context: ModelContext) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}

/// A progress-cursor row; rows for different books are independent streams.
@discardableResult
@MainActor
func insertBudgetCursor(
    id: String,
    bookID: String,
    createdAt: Date,
    in context: ModelContext
) -> PendingMutation {
    let mutation = PendingMutation(
        mutationId: id,
        userId: "account-a",
        kindRaw: MutationKind.progressCursor.rawValue,
        payloadJSON: "{\"bookId\":\"\(bookID)\",\"chapterId\":\"ch-1\"}",
        createdAt: createdAt
    )
    context.insert(mutation)
    return mutation
}

/// Throws the same `AppError` on every dispatch and counts the calls.
actor BudgetAlwaysThrowingClient: APIClientProtocol {
    private(set) var callCount = 0
    private let error: AppError

    init(_ error: AppError) { self.error = error }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        callCount += 1
        throw error
    }
}

struct BudgetInstant: InstantProtocol {
    var offset: Duration
    func advanced(by duration: Duration) -> BudgetInstant { BudgetInstant(offset: offset + duration) }
    func duration(to other: BudgetInstant) -> Duration { other.offset - offset }
    static func < (lhs: BudgetInstant, rhs: BudgetInstant) -> Bool { lhs.offset < rhs.offset }
}

/// A clock that moves only when the test advances it. A sleeper wakes once
/// `now` reaches its deadline, or throws when its task is cancelled.
final class BudgetManualClock: Clock, @unchecked Sendable {
    typealias Instant = BudgetInstant

    private struct Sleeper {
        let deadline: BudgetInstant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = BudgetInstant(offset: .zero)
    private var sleepers: [UInt64: Sleeper] = [:]
    private var cancelled: Set<UInt64> = []
    private var nextID: UInt64 = 0

    var now: BudgetInstant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    var sleeperCount: Int { lock.withLock { sleepers.count } }
    var earliestDeadline: BudgetInstant? { lock.withLock { sleepers.values.map(\.deadline).min() } }

    func advance(to instant: BudgetInstant) {
        let woken: [Sleeper] = lock.withLock {
            current = max(current, instant)
            let due = sleepers.filter { $0.value.deadline <= current }
            due.keys.forEach { sleepers[$0] = nil }
            return Array(due.values)
        }
        woken.forEach { $0.continuation.resume() }
    }

    func sleep(until deadline: BudgetInstant, tolerance: Duration?) async throws {
        let id: UInt64 = lock.withLock {
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = lock.withLock {
                    if cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= current { return .success(()) }
                    sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let sleeper: Sleeper? = lock.withLock {
                guard let sleeper = sleepers.removeValue(forKey: id) else {
                    cancelled.insert(id)
                    return nil
                }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }
}

actor BudgetCompletionFlag {
    private(set) var isDone = false
    func markDone() { isDone = true }
}

/// Runs `work` to completion while advancing `clock` to the earliest pending
/// sleeper each time the work is quiescent (the set of sleepers stopped
/// changing). Bounded: at most `maxAdvances` advances and about 2 s of real
/// waiting per step, so a reverted fix fails instead of hanging.
func driveToCompletion(
    clock: BudgetManualClock,
    maxAdvances: Int = 64,
    _ work: @escaping @Sendable () async -> Void
) async {
    let flag = BudgetCompletionFlag()
    let task = Task {
        await work()
        await flag.markDone()
    }
    for _ in 0..<maxAdvances {
        var stablePolls = 0
        var lastCount = -1
        for _ in 0..<1_000 {
            if await flag.isDone { break }
            let count = clock.sleeperCount
            stablePolls = (count == lastCount && count > 0) ? stablePolls + 1 : 0
            lastCount = count
            if stablePolls >= 5 { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if await flag.isDone { break }
        if let next = clock.earliestDeadline { clock.advance(to: next) }
    }
    task.cancel()
    await task.value
}
