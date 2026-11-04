import CoreKit
import Foundation

// Step-up waiters, moved verbatim out of SessionManager.swift, which sits at the
// 600-line lint limit.
extension SessionManager {
    public func stepUp() async throws {
        try await stepUp(expectedAccountID: nil)
    }

    func stepUp(expectedAccountID: String?) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                registerStepUpWaiter(
                    waiterID,
                    expectedAccountID: expectedAccountID,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelStepUpWaiter(waiterID)
            }
        }
    }

    private func registerStepUpWaiter(
        _ waiterID: UUID,
        expectedAccountID: String?,
        continuation: CheckedContinuation<Void, Error>
    ) {
        guard !Task.isCancelled, let identity = currentIdentity,
              expectedAccountID == nil || identity.subject == expectedAccountID else {
            continuation.resume(throwing: Task.isCancelled ? CancellationError() : AppError.unauthenticated)
            return
        }
        switch authState {
        case .signedIn, .reauthRequired:
            stepUpWaiters[waiterID] = StepUpWaiter(
                generation: sessionGeneration,
                identity: identity,
                continuation: continuation
            )
            authState = .reauthRequired
        case .unknown, .signedOut, .reconnecting:
            continuation.resume(throwing: AppError.unauthenticated)
        }
    }

    /// Internal until a real Cognito step-up challenge can supply a
    /// generation-bound proof. The current UI never calls this method.
    func stepUpCompleted() {
        guard case .reauthRequired = authState,
              let identity = currentIdentity,
              !stepUpWaiters.isEmpty,
              stepUpWaiters.values.allSatisfy({
                  $0.generation == sessionGeneration && $0.identity == identity
              }) else {
            return
        }
        let waiters = stepUpWaiters
        stepUpWaiters.removeAll()
        authState = .signedIn(identity)
        for waiter in waiters.values { waiter.continuation.resume() }
    }

    public func stepUpCancelled() async {
        await signOut()
    }

    private func cancelStepUpWaiter(_ waiterID: UUID) {
        guard let waiter = stepUpWaiters.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if stepUpWaiters.isEmpty,
           case .reauthRequired = authState,
           let currentIdentity {
            authState = .signedIn(currentIdentity)
        }
    }

    func failAllStepUpWaiters(with error: Error) {
        let waiters = stepUpWaiters
        stepUpWaiters.removeAll()
        for waiter in waiters.values { waiter.continuation.resume(throwing: error) }
    }

    var stepUpWaiterCount: Int { stepUpWaiters.count }
}
