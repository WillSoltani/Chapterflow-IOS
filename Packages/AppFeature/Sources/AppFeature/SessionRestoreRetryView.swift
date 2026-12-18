import AuthKit
import DesignSystem
import Persistence
import SwiftUI

// What launch shows while `authState` is `.unknown` (DEADLINE,
// CR2-networking-auth-core-07, W4-SESSION-NETWORK Invariant 6). Restoration
// can no longer leave a bare spinner up forever: `SessionManager` resolves it
// within `restoreDeadline`, and when the sign-in service could not be reached
// and there was no usable local evidence, it reports `.retryAvailable` while
// `authState` stays `.unknown`. This gate renders that state as the retry view.

/// The content of the `.unknown` launch gate (an explicit sign-out in
/// progress is rendered by `AppRootView` before this gate is consulted).
enum SessionLaunchContent: Equatable {
    /// Restoration is running, or nothing has started one yet.
    case restoring
    /// The sign-in service could not be reached: offer **Try again**.
    case retry

    static func resolve(restorationStatus: SessionRestorationStatus) -> SessionLaunchContent {
        switch restorationStatus {
        case .retryAvailable:
            return .retry
        case .idle, .restoring:
            return .restoring
        }
    }
}

/// The `.unknown` branch of the auth-gated root while no sign-out is running.
struct SessionLaunchGateView: View {
    let session: SessionManager

    var body: some View {
        switch SessionLaunchContent.resolve(restorationStatus: session.restorationStatus) {
        case .restoring:
            ProgressView()
                .accessibilityLabel("Loading")
        case .retry:
            SessionRestoreRetryView(session: session)
        }
    }
}

/// The retry state's copy. It says only what is known: the sign-in service
/// did not answer. It never claims the user is signed out.
enum SessionRestoreRetryContent {
    static let heading: LocalizedStringResource = "Can't reach ChapterFlow sign-in."
    static let message: LocalizedStringResource = "Check your connection, then try again."
    static let tryAgain: LocalizedStringResource = "Try Again"
}

/// Shown when restoration could not reach the sign-in service. **Try Again**
/// re-runs restoration exactly once per tap.
struct SessionRestoreRetryView: View {
    let session: SessionManager

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(SessionRestoreRetryContent.heading)
            } icon: {
                Image(systemName: "wifi.exclamationmark")
            }
            .accessibilityAddTraits(.isHeader)
        } description: {
            Text(SessionRestoreRetryContent.message)
        } actions: {
            Button {
                tryAgain()
            } label: {
                Text(SessionRestoreRetryContent.tryAgain)
            }
            .buttonStyle(.borderedProminent)
        }
        .accessibilityElement(children: .contain)
    }

    /// One tap: one restoration. Outside the retry state (a restoration this
    /// tap already started) it starts nothing and returns `false`.
    @discardableResult
    func tryAgain() -> Bool {
        session.retryRestoration()
    }
}

#if DEBUG
#Preview("Restore retry") {
    SessionRestoreRetryView(session: SessionManager(tokenStore: InMemoryTokenStore()))
}
#endif
