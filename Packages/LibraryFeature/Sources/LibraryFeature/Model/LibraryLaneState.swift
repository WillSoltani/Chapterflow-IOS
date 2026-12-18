import Foundation

/// The load state of a single, independently-loading content lane on the
/// Home / Discover surfaces (WP-DISCOVER-01, CF-040).
///
/// The resilience contract requires that the public catalog lane and the
/// private lanes (progress / saved) each carry their OWN state so one lane's
/// failure never blanks a sibling. Every surface lane is described by this
/// enum; the view renders each lane's designed treatment from its own value.
public enum LibraryLaneState: Equatable, Sendable {
    /// Not yet requested (also the resting state of a private lane for guests).
    case idle
    /// A load is in flight. Cached content (if any) stays on screen underneath.
    case loading
    /// The lane holds current (or retained-cached) content.
    case loaded
    /// The lane failed; the associated value is already-humanized copy safe to
    /// show. Cached content for the lane is retained, never erased.
    case error(String)

    /// `true` when the lane is in its `.error` state — the signal to render the
    /// lane's inline error/retry treatment.
    public var isError: Bool {
        if case .error = self { return true }
        return false
    }
}
