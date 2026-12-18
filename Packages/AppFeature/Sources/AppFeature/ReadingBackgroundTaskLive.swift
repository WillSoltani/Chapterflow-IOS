import Foundation
import ReaderFeature

// MARK: - The reader's background-task assertion (CL-018)

/// `UIApplication`'s background tasks, as the reader asks for them.
///
/// ReaderFeature cannot reference `UIApplication` (it builds and tests on macOS
/// and is usable from extensions), so it asks through ``ReadingBackgroundTask``
/// and this host type answers. It delegates to W0-ENGAGE02's seam
/// (`SystemBackgroundTasks`, `BackgroundTaskAssertions.swift`), so there is one
/// `beginBackgroundTask` call site in the app and the iOS builds compile it.
/// Injected through the `ReadingFlowView(` construction in `AppRootView`.
@MainActor
final class ReadingBackgroundTaskLive: ReadingBackgroundTask {
    private let tasks: any BackgroundTaskAsserting

    init(tasks: any BackgroundTaskAsserting = SystemBackgroundTasks.shared) {
        self.tasks = tasks
    }

    func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> ReadingBackgroundAssertion? {
        tasks.beginAssertion(named: name, onExpiry: onExpiry)
            .map { ReadingBackgroundAssertion(rawValue: $0.rawValue) }
    }

    func endAssertion(_ assertion: ReadingBackgroundAssertion) {
        tasks.endAssertion(BackgroundTaskAssertion(rawValue: assertion.rawValue))
    }
}
