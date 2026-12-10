import CoreKit
import Foundation
import os
import Testing

/// NL-app-store-submission-17 (invariants 36-37): every BGTask identifier is
/// registered once, synchronously, at launch; the late callees only attach;
/// every delivered task completes exactly once.
@Suite("Background tasks register at launch")
@MainActor
struct BackgroundTaskLaunchRegistrationTests {

    @Test("all three identifiers register synchronously, once, from the launch entry point")
    func allThreeIdentifiersRegisterSynchronouslyOnce() throws {
        let scheduler = RecordingScheduler()
        let registrar = BackgroundTaskLaunchRegistrar(scheduler: scheduler)

        // A synchronous call: the registrations exist when it returns, with no
        // suspension point in between.
        #expect(registrar.registerAtLaunch())
        let expected = [
            "com.chapterflow.ios.syncRefresh",
            "com.chapterflow.ios.contentPrefetch",
            "com.chapterflow.ios.tokenRefresh",
        ]
        #expect(scheduler.registeredIdentifiers == expected)
        #expect(registrar.registeredIdentifiers == Set(expected))

        // A second call is a no-op: the system raises on a duplicate.
        #expect(!registrar.registerAtLaunch())
        #expect(scheduler.registeredIdentifiers == expected)

        // The registrar registers exactly what Info.plist permits.
        let plist = try Self.permittedIdentifiers()
        #expect(Set(BackgroundTaskIdentity.all.map(\.identifier)) == plist)

        // The launch entry point calls it first in `ChapterFlowApp.init()`,
        // outside any Task or await and before the DEBUG / non-DEBUG split.
        let initBody = try Self.body(
            of: "init() {", in: Self.source("ChapterFlow/ChapterFlowApp.swift")
        )
        let firstStatement = Self.codeLines(initBody).first
        #expect(firstStatement == "BackgroundTaskLaunchRegistrar.shared.registerAtLaunch()")
    }

    @Test("BGTaskScheduler registration happens in exactly one production place")
    func registrationHasExactlyOneProductionCaller() throws {
        let token = "BGTaskScheduler.shared.register("
        let files = try Self.productionSources()
        let registering = files.filter { Self.codeLines($0.text).contains { $0.contains(token) } }
        #expect(registering.map(\.path) == ["Packages/CoreKit/Sources/CoreKit/BackgroundSync/BackgroundSyncCoordinator.swift"])
        let coordinator = try #require(registering.first)
        #expect(Self.codeLines(coordinator.text).filter { $0.contains(token) }.count == 1)

        // Neither late callee registers: each only attaches.
        let attachOnly = [
            ("Packages/CoreKit/Sources/CoreKit/BackgroundSync/BackgroundSyncCoordinator.swift",
             "public nonisolated func registerBackgroundTasks() {"),
            ("Packages/AuthKit/Sources/AuthKit/SessionManager+BGTask.swift",
             "public nonisolated func registerBackgroundRefresh("),
        ]
        for (path, signature) in attachOnly {
            let body = Self.codeLines(try Self.body(of: signature, in: Self.source(path))).joined(separator: "\n")
            #expect(body.contains(".attach("), "\(path) must attach its handler")
            #expect(!body.contains("BGTaskScheduler"), "\(path) must not register with the system scheduler")
        }

        // The launch registration has one production caller: the app's init.
        let launchCallers = files
            .filter { Self.codeLines($0.text).contains { $0.contains(".registerAtLaunch()") } }
            .map(\.path)
        #expect(launchCallers == ["ChapterFlow/ChapterFlowApp.swift"])
    }

    @Test("a task delivered before the graph exists completes without work and is rescheduled")
    func taskBeforeGraphCompletesWithoutWorkAndReschedules() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let scheduler = RecordingScheduler()
        let registrar = BackgroundTaskLaunchRegistrar(scheduler: scheduler, now: { now })
        registrar.registerAtLaunch()
        let ran = Counter()
        registrar.attach(.tokenRefresh) { run in
            ran.increment()
            run.complete(success: true)
        }

        let task = FakeDeliveredTask()
        try scheduler.deliver(task, to: BackgroundTaskIdentity.syncRefresh.identifier)

        // Completed at once, unsuccessfully, with no handler run.
        #expect(task.completions == [false])
        #expect(ran.value == 0)
        #expect(scheduler.submissions == [
            Submission(identifier: "com.chapterflow.ios.syncRefresh", earliestBegin: now.addingTimeInterval(15 * 60)),
        ])

        // An expiration after that completes nothing more.
        task.fireExpiration()
        #expect(task.completions == [false])
    }

    @Test("every delivered task completes exactly once", .timeLimit(.minutes(1)))
    func everyDeliveredTaskCompletesExactlyOnce() async throws {
        let scheduler = RecordingScheduler()
        let registrar = BackgroundTaskLaunchRegistrar(scheduler: scheduler)
        registrar.registerAtLaunch()

        // A handler that completes twice reaches the system once.
        let completedTwice = BackgroundTaskSignal()
        registrar.attach(.syncRefresh) { run in
            run.complete(success: true)
            run.complete(success: false)
            completedTwice.signal()
        }
        let twice = FakeDeliveredTask()
        try scheduler.deliver(twice, to: BackgroundTaskIdentity.syncRefresh.identifier)
        #expect(await twice.completed.wait(), "the first system completion was never delivered")
        #expect(await completedTwice.wait(), "the handler never attempted the second completion")
        #expect(twice.completions.count == 1)
        #expect(twice.completions == [true])

        // A handler that forgets is completed, unsuccessfully, by the registrar.
        registrar.attach(.contentPrefetch) { _ in }
        let forgot = FakeDeliveredTask()
        try scheduler.deliver(forgot, to: BackgroundTaskIdentity.contentPrefetch.identifier)
        #expect(await forgot.completed.wait(), "the registrar never supplied a completion")
        #expect(forgot.completions.count == 1)
        // The registrar exposes no signal for a second, unexpected completion.
        try await Task.sleep(for: .milliseconds(50))
        #expect(forgot.completions == [false])
    }

    @Test("expiration cancels the work and completes the task", .timeLimit(.minutes(1)))
    func expirationCancelsTheWorkAndCompletes() async throws {
        let scheduler = RecordingScheduler()
        let registrar = BackgroundTaskLaunchRegistrar(scheduler: scheduler)
        registrar.registerAtLaunch()
        let started = BackgroundTaskSignal()
        let starts = Counter()
        let cancelled = Counter()
        let reachedLateCompletion = BackgroundTaskSignal()
        let pendingWork = AsyncStream<Void>.makeStream()
        defer { pendingWork.continuation.finish() }

        registrar.attach(.tokenRefresh) { run in
            let work = Task {
                var iterator = pendingWork.stream.makeAsyncIterator()
                _ = await iterator.next()
                if Task.isCancelled { cancelled.increment() }
            }
            run.onExpiration { work.cancel() }
            starts.increment()
            started.signal()
            await work.value
            // Late: the expiration already completed the task.
            run.complete(success: true)
            reachedLateCompletion.signal()
        }

        let task = FakeDeliveredTask()
        try scheduler.deliver(task, to: BackgroundTaskIdentity.tokenRefresh.identifier)
        try #require(await started.wait(), "the work never registered its cancellation")
        #expect(starts.value == 1)
        #expect(task.completions.isEmpty)

        task.fireExpiration()
        #expect(task.completions == [false])
        #expect(await reachedLateCompletion.wait(), "expiration did not cancel the work")
        #expect(cancelled.value == 1)
        #expect(task.completions == [false])
    }

    // MARK: - Helpers

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AppFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AppFeature
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    private static func permittedIdentifiers() throws -> Set<String> {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("Config/Info.plist"))
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        return Set(try #require(plist["BGTaskSchedulerPermittedIdentifiers"] as? [String]))
    }

    /// The text between `signature`'s opening brace and its matching close.
    private static func body(of signature: String, in source: String) throws -> String {
        let start = try #require(source.range(of: signature), "missing \(signature)")
        let open = try #require(source[start.lowerBound...].firstIndex(of: "{"))
        var depth = 0
        var index = open
        while index < source.endIndex {
            switch source[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(source[source.index(after: open)..<index]) }
            default: break
            }
            index = source.index(after: index)
        }
        throw BodyNotFound()
    }

    private struct BodyNotFound: Error {}

    /// Trimmed lines with `//` comments and blank lines removed.
    private static func codeLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let code = line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line)
                return code.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
    }

    /// Every Swift source that ships: no tests, no build products.
    private static func productionSources() throws -> [(path: String, text: String)] {
        let root = repoRoot.standardizedFileURL
        let enumerator = try #require(FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ))
        var files: [(path: String, text: String)] = []
        let skipped: Set<String> = ["Tests", "ChapterFlowUITests", "DerivedData", "node_modules"]
        while let url = enumerator.nextObject() as? URL {
            if skipped.contains(url.lastPathComponent) || url.lastPathComponent.hasSuffix("Tests") {
                enumerator.skipDescendants()
                continue
            }
            guard url.pathExtension == "swift" else { continue }
            let path = String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))
            files.append((path, try String(contentsOf: url, encoding: .utf8)))
        }
        return files.sorted { $0.path < $1.path }
    }
}

// MARK: - Fakes

private struct Submission: Equatable, Sendable {
    let identifier: String
    let earliestBegin: Date
}

private final class RecordingScheduler: BackgroundTaskScheduling {
    private struct State: Sendable {
        var registrations: [(String, @Sendable (any DeliveredBackgroundTask) -> Void)] = []
        var submissions: [Submission] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func register(
        identifier: String,
        launchHandler: @escaping @Sendable (any DeliveredBackgroundTask) -> Void
    ) -> Bool {
        state.withLock { $0.registrations.append((identifier, launchHandler)) }
        return true
    }

    func submit(_ task: BackgroundTaskIdentity, earliestBegin: Date) {
        state.withLock {
            $0.submissions.append(Submission(identifier: task.identifier, earliestBegin: earliestBegin))
        }
    }

    var registeredIdentifiers: [String] { state.withLock { $0.registrations.map(\.0) } }
    var submissions: [Submission] { state.withLock(\.submissions) }

    /// Delivers `task` the way the system does: through the launch handler.
    func deliver(_ task: FakeDeliveredTask, to identifier: String) throws {
        let handler = try #require(state.withLock { state in
            state.registrations.first { $0.0 == identifier }?.1
        })
        handler(task)
    }
}

private final class FakeDeliveredTask: DeliveredBackgroundTask {
    private struct State: Sendable {
        var completions: [Bool] = []
        var expiration: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    let completed = BackgroundTaskSignal()

    func setTaskCompleted(success: Bool) {
        state.withLock { $0.completions.append(success) }
        completed.signal()
    }

    func setExpirationHandler(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.expiration = handler }
    }

    var completions: [Bool] { state.withLock(\.completions) }

    func fireExpiration() {
        state.withLock(\.expiration)?()
    }
}

private final class Counter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

/// Buffered once so the producer may signal before the test begins waiting.
/// AsyncStream also wakes the waiter when Swift Testing cancels on a time limit.
private struct BackgroundTaskSignal: Sendable {
    private let event = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))

    func signal() {
        event.continuation.yield(())
        event.continuation.finish()
    }

    func wait() async -> Bool {
        var iterator = event.stream.makeAsyncIterator()
        return await iterator.next() != nil
    }
}
