import SwiftUI
import DesignSystem

/// Toolbar button that presents block and report actions for a user profile.
///
/// Drop this into a `NavigationStack` toolbar. It shows a context menu with
/// block/unblock and report items. Blocked-user enforcement in P7.1's public
/// profile variant is signalled via the `isBlocked` binding.
public struct SafetyMenuButton: View {

    let displayName: String?
    let isBlocked: Bool
    /// Whether a block can actually be placed on the person this menu is about.
    ///
    /// `false` where the surface knows a name but not an identity — a gift whose
    /// sender the backend declines to identify (WP-SAFE-03). The menu then
    /// carries the report it can genuinely file and no Block, because a Block
    /// that could hide nobody is a control that appears to do something and does
    /// not (AGENTS §14). Defaults to `true`: every surface that has a user id
    /// can block them.
    let canBlock: Bool
    let isLoading: Bool
    let onBlockTapped: () -> Void
    let onUnblockTapped: () -> Void
    let onReportTapped: () -> Void

    public init(
        displayName: String?,
        isBlocked: Bool,
        canBlock: Bool = true,
        isLoading: Bool = false,
        onBlockTapped: @escaping () -> Void,
        onUnblockTapped: @escaping () -> Void,
        onReportTapped: @escaping () -> Void
    ) {
        self.displayName = displayName
        self.isBlocked = isBlocked
        self.canBlock = canBlock
        self.isLoading = isLoading
        self.onBlockTapped = onBlockTapped
        self.onUnblockTapped = onUnblockTapped
        self.onReportTapped = onReportTapped
    }

    public var body: some View {
        Menu {
            if isBlocked {
                Button {
                    onUnblockTapped()
                } label: {
                    Label("Unblock", systemImage: "person.badge.plus")
                }
                Divider()
            } else if canBlock {
                Button(role: .destructive) {
                    onBlockTapped()
                } label: {
                    Label("Block", systemImage: "hand.raised")
                }
                Divider()
            }

            Button(role: .destructive) {
                onReportTapped()
            } label: {
                Label("Report", systemImage: "flag")
            }
        } label: {
            if isLoading {
                ProgressView()
                    .scaleEffect(0.8)
            } else {
                Image(systemName: "ellipsis.circle")
                    .accessibilityLabel("More actions")
            }
        }
        .disabled(isLoading)
    }
}

// MARK: - Previews

#if DEBUG
#Preview("SafetyMenuButton — unblocked") {
    NavigationStack {
        Color.clear
            .navigationTitle("Preview")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    SafetyMenuButton(
                        displayName: "Alice",
                        isBlocked: false,
                        onBlockTapped: {},
                        onUnblockTapped: {},
                        onReportTapped: {}
                    )
                }
            }
    }
}

#Preview("SafetyMenuButton — report only (no blockable identity)") {
    NavigationStack {
        Color.clear
            .navigationTitle("Preview")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    SafetyMenuButton(
                        displayName: nil,
                        isBlocked: false,
                        canBlock: false,
                        onBlockTapped: {},
                        onUnblockTapped: {},
                        onReportTapped: {}
                    )
                }
            }
    }
}

#Preview("SafetyMenuButton — blocked") {
    NavigationStack {
        Color.clear
            .navigationTitle("Preview")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    SafetyMenuButton(
                        displayName: "Alice",
                        isBlocked: true,
                        onBlockTapped: {},
                        onUnblockTapped: {},
                        onReportTapped: {}
                    )
                }
            }
    }
}
#endif
