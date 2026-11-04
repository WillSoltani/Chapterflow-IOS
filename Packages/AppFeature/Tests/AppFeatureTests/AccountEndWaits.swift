import Foundation

/// Polls `condition` for up to thirty seconds of real time.
///
/// The account-end teardowns (deleted on the server, deactivated) run the
/// whole sign-out transaction: scope invalidation, the token mirror, device
/// unregistration and the store wipers. Under a parallel build on this host
/// that took longer than `stackEventually`'s five seconds (8.6 s once), so
/// their end is waited for with this bound. It only waits longer; every
/// assertion after it is unchanged.
@MainActor
func teardownEnded(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<3_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
