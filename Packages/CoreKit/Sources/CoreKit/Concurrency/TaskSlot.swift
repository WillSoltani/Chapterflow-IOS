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

    public init() {}

    /// `true` while a task occupies the slot.
    ///
    /// Note: a task that has run to completion still occupies the slot until
    /// the next ``start(_:)`` or ``cancel()``. Single-flight call sites that
    /// must not restart an already-launched operation therefore guard on this
    /// value, preserving the previous `guard someTask == nil` semantics.
    public var isRunning: Bool { task != nil }

    /// Cancels any existing task and starts a new one in its place.
    ///
    /// The operation runs on the main actor. Cancelling the prior task is
    /// synchronous; the replacement is installed before this method returns.
    public func start(_ operation: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task { await operation() }
    }

    /// Cancels the current task and empties the slot.
    public func cancel() {
        task?.cancel()
        task = nil
    }

    // concurrency-invariant: `task` is only ever read or written on the main
    // actor. `isolated deinit` keeps that true at deallocation, so no
    // `nonisolated(unsafe)` / `@unchecked Sendable` opt-out is required.
    isolated deinit {
        task?.cancel()
    }
}
