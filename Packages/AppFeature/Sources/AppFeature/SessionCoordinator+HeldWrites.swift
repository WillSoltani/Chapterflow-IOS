import Foundation

// MARK: - Held writes (CL-078)

extension SessionCoordinator {

    /// Settings' Try Again: re-sends the active account's writes held at the retry
    /// ceiling. With no active account there is nothing of anyone's to send.
    func retryHeldWrites() async {
        guard let scope = activeSessionScope, let engine = scope.graph?.syncEngine else { return }
        await engine.retryHeldWrites(userId: scope.context.accountID)
    }
}
