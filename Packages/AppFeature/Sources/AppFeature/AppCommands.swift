import SwiftUI
import AuthKit
#if canImport(UIKit)
import UIKit
#endif

// MARK: - The hardware-keyboard commands (CL-173, OD-16)

/// One command the scene offers a hardware keyboard: ⌘1–⌘5 select the five
/// tabs, ⌘F opens search.
enum AppCommand: CaseIterable, Sendable {
    case home, library, reviews, profile, settings, search

    /// The tab a tab command selects; `nil` for search.
    var tab: AppTab? {
        switch self {
        case .home: .home
        case .library: .library
        case .reviews: .reviews
        case .profile: .profile
        case .settings: .settings
        case .search: nil
        }
    }

    var key: KeyEquivalent {
        switch self {
        case .home: "1"
        case .library: "2"
        case .reviews: "3"
        case .profile: "4"
        case .settings: "5"
        case .search: "f"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .home: "Home"
        case .library: "Library"
        case .reviews: "Reviews"
        case .profile: "Profile"
        case .settings: "Settings"
        case .search: "Search"
        }
    }
}

/// The tab shell the commands act on.
enum AppCommandShell: Equatable {
    case signedIn, guest
}

/// What the scene's commands act on, published by `AppRootView` as a focused
/// scene value where it chooses the shell — for the signed-in and the guest
/// shell alike, and `nil` when no shell is on screen (the auth flow, a progress
/// view, recovery). Scene commands add nothing to the view tree, so this
/// publishes no accessibility element (`IPadKeyboardShortcutsView`, which did,
/// is gone).
@MainActor
struct AppCommandContext {
    let shell: AppCommandShell
    /// `false` while the reader or a modal the shell itself owns covers it
    /// (``isShellCovered(_:shell:)``): the commands are drawn disabled.
    ///
    /// A sheet, alert or popover a screen presents on its own is not in it —
    /// no shell state records one, and nothing tells this value when one
    /// appears — so under such a modal the commands still LOOK enabled; they
    /// are refused at the press by ``perform(_:)``, which re-checks the key
    /// window, and never navigate the hidden shell underneath.
    let isEnabled: Bool
    private let model: AppModel
    private let isPresentingModal: @MainActor () -> Bool

    init(
        model: AppModel,
        shell: AppCommandShell,
        isEnabled: Bool,
        isPresentingModal: @escaping @MainActor () -> Bool
    ) {
        self.model = model
        self.shell = shell
        self.isEnabled = isEnabled
        self.isPresentingModal = isPresentingModal
    }

    /// The context for what `AppRootView` is showing, or `nil` without a shell.
    static func make(
        model: AppModel,
        isReaderPresented: Bool,
        isPresentingModal: @escaping @MainActor () -> Bool = PresentedModalProbe.isPresentingModal
    ) -> AppCommandContext? {
        guard let shell = shell(
            authState: model.session.authState,
            isLocalAuthDegraded: model.presentsLocalAuthDegradedState,
            canPresentSignedOutEntry: model.canPresentSignedOutEntry,
            isGuestMode: model.isGuestMode,
            hasActiveScope: model.sessionScopePhase == .active && model.hasActiveMatchingSessionScope
        ) else { return nil }
        return AppCommandContext(
            model: model,
            shell: shell,
            isEnabled: isEnabled(
                isReaderPresented: isReaderPresented,
                isShellCovered: isShellCovered(model, shell: shell)
            ),
            isPresentingModal: isPresentingModal
        )
    }

    /// Which shell `AppRootView.authGatedContent` draws for these facts — the
    /// same branches, in the same order.
    static func shell(
        authState: AuthState,
        isLocalAuthDegraded: Bool,
        canPresentSignedOutEntry: Bool,
        isGuestMode: Bool,
        hasActiveScope: Bool
    ) -> AppCommandShell? {
        guard !isLocalAuthDegraded else { return nil }
        switch authState {
        case .unknown:
            return nil
        case .signedOut:
            return canPresentSignedOutEntry && isGuestMode ? .guest : nil
        case .signedIn, .reauthRequired, .reconnecting:
            return hasActiveScope ? .signedIn : nil
        }
    }

    static func isEnabled(isReaderPresented: Bool, isShellCovered: Bool) -> Bool {
        !isReaderPresented && !isShellCovered
    }

    /// Whether a modal the shell itself owns is up: a routed modal (paywall,
    /// subscription, inbox, blocked people), the guest's sign-in sheet, the
    /// onboarding cover or the Reauth sheet.
    static func isShellCovered(_ model: AppModel, shell: AppCommandShell) -> Bool {
        if model.router.presentedModal != nil || model.showAuthGate { return true }
        guard shell == .signedIn else { return false }
        // The scope is going (sign-out, an account switch): nothing to act on.
        guard model.hasActiveMatchingSessionScope else { return true }
        return !model.sessionCoordinator.preferences.onboardingCompleted || model.presentsReauthSurface
    }

    /// Runs `command`, unless the shell is covered — re-checked now, including
    /// every sheet, alert or popover a screen presented on its own.
    ///
    /// - Returns: whether the command navigated.
    @discardableResult
    func perform(_ command: AppCommand) -> Bool {
        guard isEnabled, !Self.isShellCovered(model, shell: shell), !isPresentingModal() else { return false }
        if let tab = command.tab {
            model.selectedTab = tab
        } else {
            // Library root, then search: exactly one search screen however
            // often ⌘F is pressed (`AppRouter.showGlobalSearch()`).
            model.showGlobalSearch()
        }
        return true
    }
}

/// Whether anything is presented over the key window's shell — a sheet, cover,
/// alert, popover or share sheet, whoever presented it. Covers the modals a
/// screen presents on its own, which no shell state records. No key window is
/// unknown, and unknown counts as covered: a command never acts on a shell it
/// cannot see.
@MainActor
enum PresentedModalProbe {
    static func isPresentingModal() -> Bool {
        #if canImport(UIKit)
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard let root = keyWindow?.rootViewController else { return true }
        return root.presentedViewController != nil
        #else
        return false
        #endif
    }
}

struct AppCommandContextKey: FocusedValueKey {
    typealias Value = AppCommandContext
}

extension FocusedValues {
    var appCommandContext: AppCommandContext? {
        get { self[AppCommandContextKey.self] }
        set { self[AppCommandContextKey.self] = newValue }
    }
}

/// The scene's ⌘ commands, registered on `ChapterFlowApp`'s `WindowGroup`.
///
/// They act on the focused scene's ``AppCommandContext``. They are drawn
/// disabled when there is none, or while the reader or a modal the shell owns
/// covers it; under a modal a screen presented on its own they are drawn enabled
/// and refused at the press (``AppCommandContext/isEnabled``).
public struct AppCommands: Commands {
    @FocusedValue(\.appCommandContext) private var context

    public init() {}

    public var body: some Commands {
        CommandMenu("Go") {
            ForEach(AppCommand.allCases.filter { $0.tab != nil }, id: \.self) { command in
                button(for: command)
            }
            Divider()
            button(for: .search)
        }
    }

    private func button(for command: AppCommand) -> some View {
        Button(command.title) { _ = context?.perform(command) }
            .keyboardShortcut(command.key, modifiers: .command)
            .disabled(Self.isDrawnDisabled(context))
    }

    /// Whether the menu and the ⌘ overlay draw the commands disabled for this
    /// context: with no shell, under the reader, or under a shell-owned modal.
    static func isDrawnDisabled(_ context: AppCommandContext?) -> Bool {
        context?.isEnabled != true
    }
}
