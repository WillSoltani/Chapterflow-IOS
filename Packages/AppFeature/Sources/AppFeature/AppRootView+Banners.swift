import SwiftUI
import DesignSystem

// MARK: - Reconnecting banner

/// A floating glass pill shown when the app is attempting to reconnect.
struct ReconnectingBanner: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: .cfSpacing8) {
            ProgressView().scaleEffect(0.8)
            Text("Reconnecting…").font(.cfFootnote)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
        .background(bannerBackground, in: Capsule())
        .padding(.top, .cfSpacing8)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityLabel("Reconnecting to the server")
    }

    private var bannerBackground: some ShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color.cfSecondaryBackground)
            : AnyShapeStyle(.regularMaterial)
    }
}

// MARK: - Reading Focus overlay

/// Full-screen overlay shown over the Profile/social tab when Reading Focus is
/// active. Communicates the suppression clearly and lets the user navigate to
/// reading content without disabling Focus.
struct ReadingFocusOverlayView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let onGoToLibrary: () -> Void

    var body: some View {
        VStack(spacing: .cfSpacing24) {
            Image(systemName: "book.pages")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(Color.cfAccent)
            VStack(spacing: .cfSpacing8) {
                Text("Reading Focus Active")
                    .font(.cfTitle3)
                    .foregroundStyle(Color.cfLabel)
                Text("Social features are hidden while your Focus is on.")
                    .font(.cfBody)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
            Button(action: onGoToLibrary) {
                Label("Go to Library", systemImage: "books.vertical")
                    .font(.cfHeadline)
                    .padding(.horizontal, .cfSpacing24)
                    .padding(.vertical, .cfSpacing12)
                    .background(Color.cfAccent, in: RoundedRectangle(cornerRadius: .cfRadius12))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if reduceTransparency {
                Color.cfBackground.ignoresSafeArea()
            } else {
                Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Reading Focus is active. Social features are hidden.")
    }
}

// MARK: - Extension inbox banner

/// A floating confirmation pill shown when the Share or Action extension saved items.
struct ExtensionInboxBanner: View {
    let count: Int
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: .cfSpacing8) {
            Image(systemName: "square.and.arrow.down")
                .font(.cfCaption.weight(.semibold))
                .foregroundStyle(Color.cfAccent)
            Text(count == 1 ? "1 item saved to Notebook" : "\(count) items saved to Notebook")
                .font(.cfFootnote)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
        .background(bannerBackground, in: Capsule())
        .padding(.top, .cfSpacing8)
        .accessibilityLabel(count == 1 ? "1 item saved to Notebook" : "\(count) items saved to Notebook")
    }

    private var bannerBackground: some ShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color.cfSecondaryBackground)
            : AnyShapeStyle(.regularMaterial)
    }
}

// MARK: - iPad keyboard shortcuts

/// Fully transparent button group that registers ⌘1–5 and ⌘F keyboard
/// shortcuts for primary navigation with a hardware keyboard. Marked hidden
/// from the accessibility tree — see the measured caveat on `.accessibilityHidden`
/// below, which is that the marking does not take.
///
/// **It has to be mounted to exist.** SwiftUI registers a `keyboardShortcut`
/// from the view hierarchy, so until WP-IPAD-02 this type — which nothing in
/// the app ever built — advertised six shortcuts that did nothing on a real
/// iPad keyboard (AGENTS §3: an API nothing calls in production is a finding).
/// It is now mounted behind both tab shells.
///
/// **Nothing currently fails if it is unmounted again.** The journeys that press
/// the keys (`IPadContextJourneyTests.testCommandNumberShortcutsReachThePrimaryTabs`
/// and `…testCommandFOpensTheSearchItIsNamedFor`) are written and are **gated
/// off** by `IPAD-KEYCOMMAND-UNPROVEN`, because the keys did not land dependably
/// enough to gate on. So this mounting is guarded by review, not by a lane, and
/// saying otherwise would be claiming a check that does not run. What *is*
/// enforced is the routing ⌘F performs, by `GlobalSearchShortcutTests`, and that
/// this view's six phantom labels never satisfy a tab locator, by
/// `testEveryPrimaryTabIsReachableAtRegularWidth`'s `isHittable` requirement.
///
/// ⌘F **opens search** rather than selecting the Library tab. Its button has
/// always been labelled "Search"; a Find shortcut that lands the user back on
/// the index they were already looking at is a control that appears to do
/// something without doing it.
struct IPadKeyboardShortcutsView: View {
    @Binding var selectedTab: AppTab

    /// Opens global search. Injected rather than reached through the shell so
    /// this stays a key-command hook and the routing stays with the one
    /// navigation owner.
    let openSearch: () -> Void

    var body: some View {
        #if os(iOS)
        ZStack {
            Button("Search", action: openSearch)
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityHidden(true)
            Button("Home") { selectedTab = .home }
                .keyboardShortcut("1", modifiers: .command)
                .accessibilityHidden(true)
            Button("Library") { selectedTab = .library }
                .keyboardShortcut("2", modifiers: .command)
                .accessibilityHidden(true)
            Button("Reviews") { selectedTab = .reviews }
                .keyboardShortcut("3", modifiers: .command)
                .accessibilityHidden(true)
            Button("Profile") { selectedTab = .profile }
                .keyboardShortcut("4", modifiers: .command)
                .accessibilityHidden(true)
            Button("Settings") { selectedTab = .settings }
                .keyboardShortcut("5", modifiers: .command)
                .accessibilityHidden(true)
        }
        .opacity(0)
        // Behind the shell and unhittable: these are key commands, which do not
        // travel through hit testing, so nothing here can intercept a touch
        // meant for the content in front of it.
        .allowsHitTesting(false)
        // Hidden on the group and on each button. Measured on iPad Pro 11-inch
        // (M5) / iOS 26.5, and recorded because the next reader will try the
        // stronger form: collapsing the group with
        // `accessibilityElement(children: .ignore)` DOES take the buttons out
        // of the accessibility tree — and takes the key commands with them, so
        // ⌘F stopped working (measured: 15 s timeout, having passed 3 of 3
        // immediately before). A shortcut that exists is worth more than a tree
        // that is tidy; the residue is documented in docs/ios/IPAD-SUPPORT.md
        // rather than traded for the feature.
        .accessibilityHidden(true)
        #else
        EmptyView()
        #endif
    }
}
