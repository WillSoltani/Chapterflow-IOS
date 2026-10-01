import Models
import SocialFeature
import SwiftUI

// W2-SOCIAL-SURFACES — the chapter sheet's reflections part (CL-114, invariants
// 9 and 10).
//
// The chapter sheet (W2-SURFACES) and the reflections part (SocialFeature) meet
// here through base types only: the sheet takes one closure of exactly the type
// below, and this is the one builder of that type. Connecting the two is one
// argument at the sheet's call site: `socialReflectionsPartBuilder`.
//
// The builder constructs no repository and no outbox. It builds the part from
// the session scope's own social repository (`socialRepository`, which only an
// active matching scope vends) and from the arguments it is given.

extension SessionCoordinator {

    /// The chapter sheet's reflections part builder, or `nil` while no account
    /// session scope is active (signed out, mid-switch, or a scope that failed
    /// to build).
    ///
    /// The closure resolves the scope each time it is called, so one obtained
    /// under account A and called after a switch to B builds B's part, and one
    /// called with no active scope draws nothing. The part is keyed by the
    /// scope instance: its model, and any draft in it, end with the scope that
    /// built it and never reach the next account.
    var socialReflectionsPartBuilder: (
        @MainActor (_ bookId: String, _ chapterNumber: Int, _ examples: [ResolvedExample]) -> AnyView
    )? {
        guard hasActiveMatchingSessionScope else { return nil }
        return { [weak self] bookId, chapterNumber, examples in
            guard let self, let scopeID = self.activeScopeInstanceID else { return AnyView(EmptyView()) }
            return AnyView(
                ReflectionsView(
                    repository: self.socialRepository,
                    bookId: bookId,
                    chapterN: chapterNumber,
                    examples: examples
                )
                .id(scopeID)
            )
        }
    }
}
