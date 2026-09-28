import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Background-task assertion seam (W0-ENGAGE02, invariant 9)
//
// The App Group snapshot is published as the app leaves the foreground. That
// publish makes network requests and then writes, and iOS suspends an app
// shortly after it backgrounds: without an assertion the process can be frozen
// between the requests and the write. `UIApplication.beginBackgroundTask` is
// the assertion, but a call under `canImport(UIKit)` is compiled only by the
// app build, never by `swift test` on macOS — so the POLICY (one assertion,
// begun before the first request, ended exactly once) lives behind this seam
// where the package tests can see it.

/// One granted assertion.
struct BackgroundTaskAssertion: Hashable, Sendable {
    let rawValue: Int
}

/// The extra time iOS grants an app that has just left the foreground.
@MainActor
protocol BackgroundTaskAsserting: AnyObject {
    /// Begins one assertion. `onExpiry` runs if iOS takes the time back before
    /// it is ended. `nil` when no time was granted.
    func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> BackgroundTaskAssertion?
    func endAssertion(_ assertion: BackgroundTaskAssertion)
}

/// The production seam: `UIApplication`'s background tasks. On a platform
/// without UIKit no time is granted, and the publish runs unasserted.
@MainActor
final class SystemBackgroundTasks: BackgroundTaskAsserting {
    static let shared = SystemBackgroundTasks()

    func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> BackgroundTaskAssertion? {
        #if canImport(UIKit)
        let identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated { onExpiry() }
        }
        guard identifier != .invalid else { return nil }
        return BackgroundTaskAssertion(rawValue: identifier.rawValue)
        #else
        return nil
        #endif
    }

    func endAssertion(_ assertion: BackgroundTaskAssertion) {
        #if canImport(UIKit)
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: assertion.rawValue))
        #endif
    }
}

/// Holds one assertion across one unit of background work and ends it exactly
/// once — when the work finishes or when iOS expires it, whichever is first.
@MainActor
final class BackgroundAssertionHold {
    private let tasks: any BackgroundTaskAsserting
    private var assertion: BackgroundTaskAssertion?
    private var isEnded = false

    init(tasks: any BackgroundTaskAsserting) {
        self.tasks = tasks
    }

    func begin(named name: String, onExpiry: @escaping @MainActor @Sendable () -> Void) {
        assertion = tasks.beginAssertion(named: name) { [weak self] in
            onExpiry()
            self?.end()
        }
    }

    func end() {
        guard !isEnded else { return }
        isEnded = true
        if let assertion { tasks.endAssertion(assertion) }
    }
}
