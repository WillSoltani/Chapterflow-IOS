import CoreKit
import Foundation
import Persistence

// Internal value types backing SessionManager's single-flight refresh, the
// serialized provider sign-in, and step-up waiters. Kept module-internal (not
// file-private) so the SessionManager implementation can live across focused
// extension files without inflating any single file past the length budget.

struct RefreshFlight {
    let id: UUID
    let generation: UInt64
    let identity: SessionIdentity
    var waiters: [UUID: CheckedContinuation<StoredTokens, Error>]
    var task: Task<Void, Never>?
}

struct SignInFlight {
    let id: UUID
    let generation: UInt64
    /// `nil` is a sign-in the reader cancelled (the hosted UI's closed sheet).
    let task: Task<VerifiedSession?, Error>
}

struct StepUpWaiter {
    let generation: UInt64
    let identity: SessionIdentity
    let continuation: CheckedContinuation<Void, Error>
}
