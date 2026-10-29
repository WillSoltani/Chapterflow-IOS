@testable import AuthKit
import CoreKit
import Foundation
import Persistence
import SwiftUI
import Testing
@testable import AppFeature

/// DEADLINE (CR2-networking-auth-core-07), red-team G: the retry state's UI
/// (W4-SESSION-NETWORK Invariant 6), in the `InvalidDevelopmentConfigurationRenderTests`
/// pattern.
///
/// Before this package `.unknown` rendered a bare `ProgressView` "Loading" for
/// as long as restoration took, which could be forever. When restoration
/// cannot reach the sign-in service and there is no usable local evidence,
/// `SessionManager` now reports `.retryAvailable` (with `authState` still
/// `.unknown`), and the launch gate renders "Can't reach ChapterFlow sign-in."
/// with a **Try Again** control that re-runs restoration once per tap.
@Suite("Session restore retry UI")
@MainActor
struct SessionRestoreRetryRenderTests {
    @Test("the retry state renders the retry view, not the spinner")
    func retryStateRoutesToTheRetryView() {
        #expect(SessionLaunchContent.resolve(restorationStatus: .retryAvailable) == .retry)
        #expect(SessionLaunchContent.resolve(restorationStatus: .restoring) == .restoring)
        #expect(SessionLaunchContent.resolve(restorationStatus: .idle) == .restoring)
    }

    @Test("the retry copy names the sign-in service and offers Try Again, never a sign-out claim")
    func retryCopy() {
        let heading = String(localized: SessionRestoreRetryContent.heading)
        let message = String(localized: SessionRestoreRetryContent.message)
        #expect(heading == "Can't reach ChapterFlow sign-in.")
        #expect(String(localized: SessionRestoreRetryContent.tryAgain) == "Try Again")
        #expect(!(heading + " " + message).localizedCaseInsensitiveContains("signed out"))
    }

    @Test("the retry view renders on the smallest phone")
    func rendersOnSmallestPhone() {
        assertRenders(SessionRestoreRetryView(session: SessionManager(tokenStore: InMemoryTokenStore())))
    }

    @Test("the retry view renders at AX5 in an animation-free transaction")
    func rendersAtAX5() {
        assertRenders(
            SessionRestoreRetryView(session: SessionManager(tokenStore: InMemoryTokenStore()))
                .environment(\.dynamicTypeSize, .accessibility5)
                .transaction {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
        )
    }

    @Test("an unreachable sign-in service with no local evidence reaches the retry view, and each Try Again tap re-runs restoration exactly once")
    func tryAgainRerunsRestorationOncePerTap() async throws {
        let cognito = OfflineCognitoSessionClient(localUser: nil)
        let store = InMemoryTokenStore()
        let session = SessionManager(authService: AuthService(
            config: makeStackConfig(host: "auth.chapterflow.test").value,
            tokenStore: store,
            sessionClient: cognito
        ))
        await session.restoreSession()

        #expect(session.authState == .unknown, "the retry state signs nobody out")
        #expect(session.restorationStatus == .retryAvailable)
        #expect(SessionLaunchContent.resolve(restorationStatus: session.restorationStatus) == .retry)
        #expect(await cognito.fetchCallCount == 1)
        #expect(await cognito.signOutCallCount == 0)

        await cognito.suspendFetches(fromCall: 2)
        let view = SessionRestoreRetryView(session: session)
        #expect(view.tryAgain(), "the first tap starts a restoration")
        #expect(await stackEventually { session.restorationStatus == .restoring })
        for _ in 0..<1_000 {
            if await cognito.fetchCallCount >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await cognito.fetchCallCount == 2)

        #expect(!view.tryAgain(), "a second tap while that restoration runs starts nothing")
        #expect(await cognito.fetchCallCount == 2)

        await cognito.releaseHeldFetches()
        #expect(await stackEventually { session.restorationStatus == .retryAvailable })
        #expect(await cognito.signOutCallCount == 0)
    }

    @Test("the .unknown branch of AppRootView mounts the launch gate, not a bare spinner")
    func appRootMountsTheLaunchGate() throws {
        let source = try appRootViewSourceWithoutComments()
        let unknownCase = try #require(source.range(of: "case .unknown:"))
        let signedOutCase = try #require(source.range(of: "case .signedOut:", range: unknownCase.upperBound..<source.endIndex))
        let branch = source[unknownCase.upperBound..<signedOutCase.lowerBound]
        #expect(branch.contains("SessionLaunchGateView("))
        #expect(!branch.contains("ProgressView()"), "a bare spinner cannot be the whole .unknown branch")
    }

    @Test("the launch gate DRAWS the retry view for a session in the retry state, and the spinner only while restoring")
    func launchGateDrawsTheLiveRestorationStatus() async throws {
        let retrying = SessionManager(authService: AuthService(
            config: makeStackConfig(host: "auth.chapterflow.test").value,
            tokenStore: InMemoryTokenStore(),
            sessionClient: OfflineCognitoSessionClient(localUser: nil)
        ))
        await retrying.restoreSession()
        try #require(retrying.restorationStatus == .retryAvailable)

        let drawnRetry = drawnViewTypeNames(SessionLaunchGateView(session: retrying))
        #expect(drawn(drawnRetry, SessionRestoreRetryView.self), "the retry state must draw Try Again: \(drawnRetry)")
        #expect(!drawn(drawnRetry, ProgressView<EmptyView, EmptyView>.self), "a retry-state gate must not draw the bare spinner")

        // The other branch, for contrast: a session nothing has restored yet.
        let idle = SessionManager(tokenStore: InMemoryTokenStore())
        let drawnIdle = drawnViewTypeNames(SessionLaunchGateView(session: idle))
        #expect(drawn(drawnIdle, ProgressView<EmptyView, EmptyView>.self))
        #expect(!drawn(drawnIdle, SessionRestoreRetryView.self))
    }

    private func assertRenders(_ view: some View) {
        let size = CGSize(width: 320, height: 568)
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2
        #if canImport(AppKit)
        #expect(renderer.nsImage?.size == size)
        #else
        #expect(renderer.uiImage?.size == size)
        #endif
    }
}
