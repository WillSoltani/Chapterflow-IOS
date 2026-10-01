import Foundation
import Testing
@testable import CoreKit

/// Red-team O (CoreKit half), CR2-networking-auth-core-11: the one-line predicate every
/// owner adopts to keep cancellation from rendering as an error.
@Suite("Error.isCancellation")
struct CancellationPredicateTests {

    @Test("true for CancellationError and URLError.cancelled")
    func cancellationKinds() {
        #expect(CancellationError().isCancellation)
        #expect(URLError(.cancelled).isCancellation)
        // A Foundation-level cancellation bridges to URLError.cancelled.
        #expect((NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled) as Error).isCancellation)
        let erased: any Error = CancellationError()
        #expect(erased.isCancellation)
    }

    @Test("false for every other error, including other URLErrors and every AppError case")
    func everythingElse() {
        let others: [any Error] = [
            URLError(.timedOut),
            URLError(.notConnectedToInternet),
            URLError(.userCancelledAuthentication),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
            NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError),
            AppError.offline,
            AppError.server(code: "cancelled", message: "cancelled", requestId: nil),
            AppError.decoding(CancellationError()),
            AppError.unauthenticated,
            AppError.rateLimited(retryAfter: nil),
        ]
        for error in others {
            #expect(!error.isCancellation, "\(error)")
        }
    }
}
