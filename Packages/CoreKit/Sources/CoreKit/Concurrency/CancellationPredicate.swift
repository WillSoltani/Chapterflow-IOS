import Foundation

extension Error {
    /// `true` when this error means "the work was cancelled", never "the work failed":
    /// a `CancellationError`, or a `URLError` whose code is `.cancelled` (including an
    /// `NSError` in `NSURLErrorDomain` with `NSURLErrorCancelled`, which bridges to it).
    ///
    /// A cancelled operation renders no text and moves no phase to an error state; the
    /// caller returns to the state it had before the work began (CR2-networking-auth-core-11).
    /// Adopt it in one line: `catch where error.isCancellation { return }`.
    public var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
