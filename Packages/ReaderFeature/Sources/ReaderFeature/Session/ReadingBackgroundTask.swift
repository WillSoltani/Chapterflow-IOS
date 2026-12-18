import Foundation

// MARK: - Background time for the reading-time commit (CL-018)
//
// When the app leaves the foreground, iOS suspends it shortly after, and it can
// then be killed with no further callback. The reader's background commit makes
// every claimed interval durable and then reports one of them live, so it needs
// the extra time `UIApplication.beginBackgroundTask` grants. `UIApplication` is
// not available to a package that builds on macOS and in app extensions, so the
// reader asks through this seam and the AppFeature host supplies the UIKit side
// (`ReadingBackgroundTaskLive`, injected through `ReadingFlowView`).

/// One granted background-task assertion, opaque to the reader.
public struct ReadingBackgroundAssertion: Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }
}

/// The extra time iOS grants an app that has just left the foreground.
@MainActor
public protocol ReadingBackgroundTask: AnyObject {
    /// Begins one assertion. `onExpiry` runs if iOS takes the time back before
    /// it is ended. `nil` when no time was granted.
    func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> ReadingBackgroundAssertion?

    /// Ends an assertion ``beginAssertion(named:onExpiry:)`` granted.
    func endAssertion(_ assertion: ReadingBackgroundAssertion)
}

/// No background time: previews, tests and any host that has none to give.
/// The commit still runs and is still durable first; it just runs unasserted.
@MainActor
public final class NoReadingBackgroundTime: ReadingBackgroundTask {
    public init() {}

    public func beginAssertion(
        named name: String,
        onExpiry: @escaping @MainActor @Sendable () -> Void
    ) -> ReadingBackgroundAssertion? { nil }

    public func endAssertion(_ assertion: ReadingBackgroundAssertion) {}
}

/// Holds one assertion across one background commit and ends it exactly once:
/// when the commit settles, or when iOS expires it, whichever comes first.
///
/// Begun in its initializer, so a hold that exists has already asked for the
/// time: the reader creates it before it claims or writes anything.
@MainActor
final class ReadingBackgroundHold {
    static let assertionName = "ChapterFlow.readingTime"

    private let tasks: any ReadingBackgroundTask
    private var assertion: ReadingBackgroundAssertion?
    private var isEnded = false

    init(beginningWith tasks: any ReadingBackgroundTask) {
        self.tasks = tasks
        assertion = tasks.beginAssertion(named: Self.assertionName) { [weak self] in
            self?.end()
        }
    }

    /// Ends the assertion. Idempotent: the settle and the expiry handler both
    /// call it, and only the first one ends anything.
    func end() {
        guard !isEnded else { return }
        isEnded = true
        if let assertion { tasks.endAssertion(assertion) }
    }
}
