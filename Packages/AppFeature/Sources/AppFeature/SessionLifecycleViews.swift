import DesignSystem
import SwiftUI

enum SessionPrivatePresentationGate {
    static func item<Item>(
        _ item: Item?,
        hasActiveMatchingScope: Bool
    ) -> Item? {
        hasActiveMatchingScope ? item : nil
    }
}

enum SessionTransitionKind: Equatable {
    case preparing
    case switchingAccounts
    case signingOut

    var visibleLabel: String {
        switch self {
        case .preparing: "Preparing your library…"
        case .switchingAccounts: "Switching accounts…"
        case .signingOut: "Signing you out…"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .preparing: "Preparing your library"
        case .switchingAccounts: "Switching accounts"
        case .signingOut: "Signing you out"
        }
    }
}

enum SignOutFailureContent {
    static let heading = "Couldn’t sign out"
    static let message = "You’re still signed in. Try again when you’re ready."
    static let retryAction = "Try Again"
    static let cancelAction = "Stay Signed In"
    static let orderedActions = [retryAction, cancelAction]
}

enum SessionScopeRecoveryContent {
    static let heading = "Your library could not be prepared"
    static let message = "Your account data is still protected. Try again, or sign out."
    static let orderedActions = ["Try Again", "Sign Out"]
    /// Shown only when this account's store failed to open or migrate.
    static let resetMessage = String(
        localized: "Your account data is still protected. Try again, sign out, or reset this library on this device. You'll see what a reset keeps before anything is deleted."
    )

    /// The actions in order. A reset is offered only for a store that will not
    /// open or migrate while protected data is available (CL-063); a locked
    /// device or any other failure shows exactly the two actions above.
    static func actions(offersReset: Bool) -> [String] {
        offersReset ? [orderedActions[0], StoreResetContent.entryAction, orderedActions[1]] : orderedActions
    }
}

struct SessionScopeRecoveryView: View {
    let onRetry: () -> Void
    let onSignOut: () -> Void

    @Environment(\.accountStoreRecovery) private var recovery
    @State private var resetFlow: StoreResetFlow?

    var body: some View {
        ContentUnavailableView {
            Label(SessionScopeRecoveryContent.heading, systemImage: "exclamationmark.triangle")
                .accessibilityAddTraits(.isHeader)
        } description: {
            Text(resetFlow == nil ? SessionScopeRecoveryContent.message : SessionScopeRecoveryContent.resetMessage)
        } actions: {
            VStack(spacing: .cfSpacing12) {
                Button(SessionScopeRecoveryContent.orderedActions[0], action: onRetry)
                    .buttonStyle(.borderedProminent)
                if let resetFlow {
                    StoreResetControls(flow: resetFlow)
                }
                Button(SessionScopeRecoveryContent.orderedActions[1], action: onSignOut)
                    .buttonStyle(.bordered)
            }
        }
        .accessibilityElement(children: .contain)
        .onAppear {
            // After a confirmed reset, the existing retry reconciles and
            // reactivates the session scope, which drains the outbox.
            if resetFlow == nil { resetFlow = recovery?.makeFlow(onReset: onRetry) }
        }
    }
}
