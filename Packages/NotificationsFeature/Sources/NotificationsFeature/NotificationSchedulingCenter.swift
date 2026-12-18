import Foundation
import os
@preconcurrency import UserNotifications

// MARK: - Protocol

/// Abstraction over `UNUserNotificationCenter` scheduling operations.
///
/// Injected into `LocalNotificationScheduler` so tests can assert on what
/// was scheduled without needing a real app bundle or OS authorization.
public protocol NotificationSchedulingCenter: Sendable {
    func isAuthorized() async -> Bool
    func addRequest(_ request: UNNotificationRequest) async throws
    func removeRequests(withIdentifiers ids: [String])
    func removeAllPendingRequests()
    func pendingRequests() async -> [UNNotificationRequest]
    /// Identifiers of the requests shown in Notification Center.
    func deliveredIdentifiers() async -> [String]
    func removeDeliveredRequests(withIdentifiers ids: [String])
}

// MARK: - System (live) implementation

/// Delegates to `UNUserNotificationCenter.current()`.
public struct SystemNotificationSchedulingCenter: NotificationSchedulingCenter {
    public init() {}

    public func isAuthorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
    }

    public func addRequest(_ request: UNNotificationRequest) async throws {
        try await UNUserNotificationCenter.current().add(request)
    }

    public func removeRequests(withIdentifiers ids: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    public func removeAllPendingRequests() {
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
    }

    public func pendingRequests() async -> [UNNotificationRequest] {
        await UNUserNotificationCenter.current().pendingNotificationRequests()
    }

    public func deliveredIdentifiers() async -> [String] {
        await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.identifier)
    }

    public func removeDeliveredRequests(withIdentifiers ids: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }
}

#if DEBUG
// MARK: - Spy (for tests and previews)

/// Records all scheduling operations. Every member reads and writes one
/// lock-guarded state, so a nonisolated `addRequest` running on the global
/// executor never races a `@MainActor` reader (a test polling
/// ``pendingIdentifiers`` while the scheduler adds).
public final class SpyNotificationCenter: NotificationSchedulingCenter, Sendable {

    private struct State {
        var added: [UNNotificationRequest] = []
        var removedBatches: [[String]] = []
        var pending: [String: UNNotificationRequest] = [:]
        var delivered: Set<String> = []
        var authorized: Bool
    }

    private let state: OSAllocatedUnfairLock<State>

    // MARK: - Recorded operations

    /// All requests added since creation (not de-duped by identifier).
    public var addedRequests: [UNNotificationRequest] { state.withLockUnchecked { $0.added } }
    /// All identifier sets passed to `removeRequests(withIdentifiers:)`.
    public var removedIdentifierBatches: [[String]] { state.withLockUnchecked { $0.removedBatches } }
    /// The simulated Notification Center (``markDelivered(_:)`` inserts).
    public var deliveredIdentifierSet: Set<String> { state.withLockUnchecked { $0.delivered } }

    // MARK: - Configuration

    /// Whether `isAuthorized()` returns `true`. Defaults to `true`.
    public var authorizedStub: Bool {
        get { state.withLockUnchecked { $0.authorized } }
        set { state.withLockUnchecked { $0.authorized = newValue } }
    }

    // MARK: - Init

    public init(authorized: Bool = true) {
        state = OSAllocatedUnfairLock(uncheckedState: State(authorized: authorized))
    }

    // MARK: - NotificationSchedulingCenter

    public func isAuthorized() async -> Bool { authorizedStub }

    public func addRequest(_ request: UNNotificationRequest) async throws {
        state.withLockUnchecked { state in
            state.pending[request.identifier] = request
            state.added.append(request)
        }
    }

    public func removeRequests(withIdentifiers ids: [String]) {
        state.withLockUnchecked { state in
            state.removedBatches.append(ids)
            for id in ids { state.pending.removeValue(forKey: id) }
        }
    }

    public func removeAllPendingRequests() {
        state.withLockUnchecked { state in
            state.removedBatches.append(Array(state.pending.keys))
            state.pending.removeAll()
        }
    }

    public func pendingRequests() async -> [UNNotificationRequest] {
        state.withLockUnchecked { Array($0.pending.values) }
    }

    public func deliveredIdentifiers() async -> [String] {
        Array(deliveredIdentifierSet)
    }

    public func removeDeliveredRequests(withIdentifiers ids: [String]) {
        state.withLockUnchecked { $0.delivered.subtract(ids) }
    }

    // MARK: - Convenience helpers for tests

    /// Simulates the system showing a request in Notification Center.
    public func markDelivered(_ identifier: String) {
        state.withLockUnchecked { _ = $0.delivered.insert(identifier) }
    }

    /// All identifiers currently in the simulated pending set.
    public var pendingIdentifiers: Set<String> { state.withLockUnchecked { Set($0.pending.keys) } }

    /// `true` if the simulated pending set contains a request with the given identifier.
    public func hasPending(id: String) -> Bool { state.withLockUnchecked { $0.pending[id] != nil } }

    /// Resets all recorded state (useful between test cases sharing the same spy).
    public func reset() {
        state.withLockUnchecked { state in
            state.added.removeAll()
            state.removedBatches.removeAll()
            state.pending.removeAll()
        }
    }
}
#endif
