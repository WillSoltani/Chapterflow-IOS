import AuthKit
import Foundation
import LibraryFeature
import Persistence
import SwiftUI
import Testing
@testable import AppFeature

/// CL-173 / OD-16 — the scene's ⌘1–⌘5 and ⌘F.
///
/// What is pinned here is when the commands may act and what they do; the key
/// press itself is proven on the iPad lane by
/// `IPadContextJourneyTests.testCommandNumberShortcutsReachThePrimaryTabs` and
/// `testCommandFOpensTheSearchItIsNamedFor`. Red-team C: make the commands
/// always enabled and "with a presented reader or modal the tab and search
/// commands are disabled" goes red.
@MainActor
@Suite("App commands (CL-173)")
struct AppCommandsTests {

    private var searchPath: NavigationPath {
        var path = NavigationPath()
        path.append(LibraryRoute.globalSearch)
        return path
    }

    private func context(
        _ model: AppModel,
        shell: AppCommandShell = .guest,
        isEnabled: Bool = true,
        modalUp: Bool = false
    ) -> AppCommandContext {
        AppCommandContext(model: model, shell: shell, isEnabled: isEnabled, isPresentingModal: { modalUp })
    }

    // MARK: - Routing

    @Test("⌘1–⌘5 select Home, Library, Reviews, Profile and Settings", arguments: [
        (AppCommand.home, AppTab.home), (.library, .library), (.reviews, .reviews),
        (.profile, .profile), (.settings, .settings),
    ])
    func tabCommands(command: AppCommand, tab: AppTab) {
        let model = makeTestAppModel()
        model.selectedTab = tab == .home ? .settings : .home
        #expect(context(model).perform(command))
        #expect(model.selectedTab == tab)
    }

    @Test("The keys are ⌘1–⌘5 and ⌘F, one each")
    func keys() {
        #expect(AppCommand.allCases.map(\.key) == ["1", "2", "3", "4", "5", "f"])
    }

    @Test("⌘F opens search with showGlobalSearch semantics: Library root, then exactly one search screen")
    func searchCommand() {
        let model = makeTestAppModel()
        model.selectedTab = .home
        model.libraryRouter.push(LibraryRoute.bookDetail(bookId: "atomic-habits"))
        let commands = context(model)

        #expect(commands.perform(.search))
        #expect(commands.perform(.search))
        #expect(commands.perform(.search))

        #expect(model.selectedTab == .library)
        #expect(model.libraryRouter.path == searchPath)
    }

    @Test("A signed-in context whose account scope has gone never navigates")
    func signedInWithoutScope() {
        // A fresh model has no active scope: the signed-in shell is going away.
        let model = makeTestAppModel()
        model.selectedTab = .home
        let commands = context(model, shell: .signedIn)
        #expect(AppCommandContext.isShellCovered(model, shell: .signedIn))
        #expect(!commands.perform(.library))
        #expect(!commands.perform(.search))
        #expect(model.selectedTab == .home)
        #expect(model.libraryRouter.isAtRoot)
    }

    // MARK: - Enablement

    @Test("with a presented reader or modal the tab and search commands are disabled")
    func disabledUnderAReaderOrModal() {
        #expect(AppCommandContext.isEnabled(isReaderPresented: false, isShellCovered: false))
        #expect(!AppCommandContext.isEnabled(isReaderPresented: true, isShellCovered: false))
        #expect(!AppCommandContext.isEnabled(isReaderPresented: false, isShellCovered: true))

        // A context built while the reader is up never navigates the shell under it.
        let model = makeTestAppModel()
        model.selectedTab = .home
        let underReader = context(model, isEnabled: false)
        for command in AppCommand.allCases {
            #expect(!underReader.perform(command))
        }
        #expect(model.selectedTab == .home)
        #expect(model.libraryRouter.isAtRoot)

        // A sheet, alert or popover a screen presented on its own, seen at the press.
        let underSheet = context(model, modalUp: true)
        for command in AppCommand.allCases {
            #expect(!underSheet.perform(command))
        }
        #expect(model.selectedTab == .home)
        #expect(model.libraryRouter.isAtRoot)
    }

    /// What the Go menu and the ⌘ overlay DRAW, through the same rule
    /// `AppCommands` applies to every button and the context `AppRootView`
    /// publishes. A modal a screen presents on its own is invisible to that
    /// context (no shell state records it), so there the commands are drawn
    /// enabled and refused at the press — exactly what docs/ios/IPAD-SUPPORT.md
    /// claims, and the owner question in the W6-IPAD-LIBRARY report.
    @Test("The menu draws the commands disabled with no shell, under the reader and under a shell-owned modal")
    func drawnDisabledState() async {
        let model = makeTestAppModel(session: SessionManager(tokenStore: InMemoryTokenStore()))
        func published(reader: Bool = false, screenModal: Bool = false) -> AppCommandContext? {
            AppCommandContext.make(model: model, isReaderPresented: reader, isPresentingModal: { screenModal })
        }
        #expect(published() == nil, "no shell yet: the auth flow")
        #expect(AppCommands.isDrawnDisabled(nil))

        model.enterGuestMode()
        await model.reconcileCurrentSession()
        model.selectedTab = .home
        #expect(published()?.shell == .guest)
        #expect(!AppCommands.isDrawnDisabled(published()))
        #expect(AppCommands.isDrawnDisabled(published(reader: true)))

        model.paywallContext = .settings
        #expect(AppCommands.isDrawnDisabled(published()), "a routed modal")
        model.showPaywall = false
        model.showAuthGate = true
        #expect(AppCommands.isDrawnDisabled(published()), "the guest's sign-in sheet")
        model.showAuthGate = false
        #expect(!AppCommands.isDrawnDisabled(published()))

        // A screen's own sheet, alert or popover: drawn enabled, refused at the press.
        let underScreenModal = published(screenModal: true)
        #expect(!AppCommands.isDrawnDisabled(underScreenModal))
        for command in AppCommand.allCases {
            #expect(underScreenModal?.perform(command) == false)
        }
        #expect(model.selectedTab == .home)
        #expect(model.libraryRouter.isAtRoot)
    }

    @Test("A routed modal or the guest's sign-in sheet covers the shell, and is re-checked at the press")
    func shellModalsCoverTheShell() {
        let model = makeTestAppModel()
        model.selectedTab = .home
        let commands = context(model)
        #expect(!AppCommandContext.isShellCovered(model, shell: .guest))

        model.paywallContext = .settings
        #expect(AppCommandContext.isShellCovered(model, shell: .guest))
        #expect(!commands.perform(.library))
        model.showPaywall = false

        model.showAuthGate = true
        #expect(AppCommandContext.isShellCovered(model, shell: .guest))
        #expect(!commands.perform(.search))
        model.showAuthGate = false

        #expect(model.selectedTab == .home)
        #expect(model.libraryRouter.isAtRoot)
        #expect(commands.perform(.library))
        #expect(model.selectedTab == .library)
    }

    @Test("Commands have a shell only where AppRootView draws one")
    func shellMirrorsTheRoot() {
        func shell(_ state: AuthState, degraded: Bool = false, entry: Bool = true, guest: Bool = false, scope: Bool = false) -> AppCommandShell? {
            AppCommandContext.shell(
                authState: state,
                isLocalAuthDegraded: degraded,
                canPresentSignedOutEntry: entry,
                isGuestMode: guest,
                hasActiveScope: scope
            )
        }
        #expect(shell(.unknown, scope: true) == nil)
        #expect(shell(.signedOut) == nil, "the auth flow is not a shell")
        #expect(shell(.signedOut, guest: true) == .guest)
        #expect(shell(.signedOut, entry: false, guest: true) == nil, "signing out shows progress")
        #expect(shell(.reauthRequired) == nil, "no active scope: a progress view")
        #expect(shell(.reauthRequired, scope: true) == .signedIn)
        #expect(shell(.reconnecting, scope: true) == .signedIn)
        #expect(shell(.reconnecting, degraded: true, scope: true) == nil, "the degraded-auth screen covers everything")
    }

    @Test("No shell, no command context: a launch, sign-in or progress screen offers no commands")
    func noShellNoContext() {
        let model = makeTestAppModel()
        // A fresh model has no identity and no guest mode: the auth flow or a gate.
        #expect(AppCommandContext.make(model: model, isReaderPresented: false) == nil)
    }
}
