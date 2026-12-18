import Foundation

/// A cancellation-safe, single-slot task holder for `@MainActor` models.
///
/// Replaces the recurring `nonisolated(unsafe) private var someTask: Task<…>`
/// escape-hatch pattern (see `docs/concurrency-hatches.md`). One `TaskSlot`
/// owns at most one live `Task` at a time:
///
/// - ``start(_:)`` cancels any prior task and installs a new one, so a rapid
///   re-trigger (e.g. a model reloading) never leaks a second concurrent task.
/// - ``cancel()`` cancels the current task and empties the slot.
/// - `deinit` cancels the current task when the owner is released, so a
///   dropped model never leaves a detached task running.
///
/// The whole type is `@MainActor`-isolated, including its deinitializer via
/// `isolated deinit`. That is what removes the escape hatch: earlier call
/// sites needed `nonisolated(unsafe)` only so a *nonisolated* `deinit` could
/// reach the stored task. Because the deinit here is main-actor isolated, the
/// stored task is touched exclusively on the main actor and needs no unsafe
/// opt-out.
///
/// Cancellation is delivered to the operation as `Task.isCancelled` /
/// `CancellationError`; the operation is responsible for treating cancellation
/// as a benign stop, never as a user-facing failure (AGENTS.md §9).
@MainActor
public final class TaskSlot {

    private var task: Task<Void, Never>?
    private var liveGeneration: UInt64?
    private var generation: UInt64 = 0

    public init() {}

    /// `true` while a task occupies the slot.
    ///
    /// Note: a task that has run to completion still occupies the slot until
    /// the next ``start(_:)`` or ``cancel()``. Single-flight call sites that
    /// must not restart an already-launched operation therefore guard on this
    /// value, preserving the previous `guard someTask == nil` semantics.
    public var isRunning: Bool { task != nil }

    /// `true` only while the installed operation is still executing.
    ///
    /// This is the other question a call site can ask, and confusing the two
    /// freezes screens: ``isRunning`` answers "has an operation been launched
    /// here" (occupancy), which is right for single-flight, while this answers
    /// "is something still driving this" (liveness). A call site that re-joins
    /// a live stream — an observer a view re-attaches on re-appearance — must
    /// use liveness, or a slot still holding the task of a finished operation
    /// makes it skip the join and render whatever it read last, forever.
    public var isLive: Bool {
        guard let task, liveGeneration != nil else { return false }
        return !task.isCancelled
    }

    /// Cancels any existing task and starts a new one in its place.
    ///
    /// The operation runs on the main actor. Cancelling the prior task is
    /// synchronous; the replacement is installed before this method returns.
    public func start(_ operation: @escaping @MainActor () async -> Void) {
        task?.cancel()
        generation &+= 1
        let generation = generation
        liveGeneration = generation
        // `weak self` keeps the slot from retaining the task that retains it;
        // the completion note is dropped if the slot is already gone.
        task = Task { [weak self] in
            await operation()
            self?.operationDidFinish(generation: generation)
        }
    }

    /// Cancels the current task and empties the slot.
    public func cancel() {
        task?.cancel()
        task = nil
        liveGeneration = nil
    }

    /// Records that the operation of `generation` returned, unless the slot has
    /// since moved on to another one.
    private func operationDidFinish(generation: UInt64) {
        guard liveGeneration == generation else { return }
        liveGeneration = nil
    }

    // concurrency-invariant: `task` is only ever read or written on the main
    // actor. `isolated deinit` keeps that true at deallocation, so no
    // `nonisolated(unsafe)` / `@unchecked Sendable` opt-out is required.
    isolated deinit {
        task?.cancel()
    }
}
