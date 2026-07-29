// WP-NOTE-02 — the notebook must be a place a reader can get to.
//
// The notebook screen, its model, its repository, its disk cache and its outbox
// are only worth having if a user can reach them. These tests pin the whole path
// the shell provides: the Library tab offers an entry point, that entry point
// pushes `LibraryRoute.notebook`, and that route resolves to a screen that
// actually renders. Delete any one link and one of these fails.

import SwiftUI
import Testing
import CoreKit
import Networking
import Persistence
import EngagementFeature
@testable import LibraryFeature

@MainActor
private func assertRenders(_ view: some View, _ label: Comment) {
    let renderer = ImageRenderer(
        content: view.frame(width: 393, height: 852)
    )
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

/// A client that answers nothing; the notebook screen's own states are covered by
/// EngagementFeature's render guards, so these tests only need it to exist.
private struct SilentAPIClient: APIClientProtocol {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw AppError.offline
    }
}

@MainActor
private func makeNotebookModel() -> NotebookModel {
    NotebookModel(
        repository: NotebookRepository(apiClient: SilentAPIClient(), accountId: "account-a")
    )
}

@MainActor
private func makeLibraryView(notebook: NotebookModel?) -> LibraryView {
    LibraryView(
        repository: PreviewData.loadedRepo,
        bookDetailRepository: PreviewData.bookDetailInProgress,
        preferences: AppPreferences(keyPrefix: "test.notebook-route."),
        store: KeyValueStore(keyPrefix: "test.notebook-route."),
        notebook: notebook
    )
}

@MainActor
@Suite("Notebook route reachability")
struct NotebookRouteReachabilityTests {

    @Test("the Library tab offers a control that pushes the notebook route")
    func notebookEntryPointPushesTheRoute() throws {
        let view = makeLibraryView(notebook: makeNotebookModel())
        let route = try #require(view.notebookEntryRoute, "the tab must offer a way in")
        #expect(route == .notebook)
    }

    @Test("the notebook route resolves to the notebook screen, and it renders")
    func notebookRouteRendersItsScreen() throws {
        let view = makeLibraryView(notebook: makeNotebookModel())

        // Concretely typed: the route lands on EngagementFeature's real notebook
        // screen, not on a placeholder that happens to produce pixels.
        let destination: NotebookView = try #require(
            view.notebookDestination(),
            "LibraryRoute.notebook must resolve to a screen"
        )
        assertRenders(
            NavigationStack { destination },
            "LibraryRoute.notebook destination"
        )
    }

    @Test("a guest is offered no notebook entry point and no destination")
    func guestHasNoNotebookEntryPoint() {
        let view = makeLibraryView(notebook: nil)

        #expect(view.notebookEntryRoute == nil, "no account, no notebook")
        #expect(view.notebookDestination() == nil, "and so no control that leads nowhere")
    }
}
