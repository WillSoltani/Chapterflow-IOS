import Foundation
import SwiftData
import Testing
@testable import Persistence

// MARK: - Opening stores concurrently

/// Opening a SwiftData store runs CoreData's table/trigger generation, which
/// mutates lazily-created state shared by every store built from the same
/// model. Two stores opening at once corrupted it and killed the whole test
/// binary with `SIGSEGV` inside `-[__NSDictionaryM setObject:forKey:]`.
///
/// These tests pin both halves of the fix: opens are funnelled through
/// ``ModelStoreOpener``, and nothing in the package opens a store around it.
@Suite("ModelStoreOpener")
struct ModelStoreOpenerTests {

    /// Twelve threads released together, each opening a store of the same
    /// schema — the shape that crashed the process.
    @Test("simultaneous opens of the same schema all succeed", .timeLimit(.minutes(1)))
    func simultaneousOpensSucceed() throws {
        let outcome = OpenOutcome()
        for _ in 0..<4 {
            try releaseTogether(threads: 12) { _ in
                do {
                    let schema = Schema(PersistenceSchemaV8.models)
                    let container = try ModelStoreOpener.open(
                        for: schema,
                        configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
                    )
                    let context = ModelContext(container)
                    context.insert(CachedKeyValue(key: UUID().uuidString, value: "v"))
                    try context.save()
                    outcome.recordSuccess()
                } catch {
                    outcome.record(error)
                }
            }
        }
        #expect(outcome.failure == nil, "an open failed: \(String(describing: outcome.failure))")
        #expect(outcome.successes == 48)
    }

    /// Opens of *different* schemas at the same moment share the same CoreData
    /// entity metadata for the models they have in common, so they take the
    /// same funnel.
    @Test("simultaneous opens of different schemas all succeed", .timeLimit(.minutes(1)))
    func simultaneousMixedSchemaOpensSucceed() throws {
        let outcome = OpenOutcome()
        for _ in 0..<4 {
            try releaseTogether(threads: 12) { index in
                do {
                    let models: [any PersistentModel.Type] = switch index % 3 {
                    case 0: PersistenceSchemaV8.models
                    case 1: PersistenceSchemaV7.models
                    default: PersistenceSchemaV6.models
                    }
                    let schema = Schema(models)
                    let plan: (any SchemaMigrationPlan.Type)? =
                        index % 3 == 0 ? PersistenceMigrationPlan.self : nil
                    _ = try ModelStoreOpener.open(
                        for: schema,
                        migrationPlan: plan,
                        configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
                    )
                    outcome.recordSuccess()
                } catch {
                    outcome.record(error)
                }
            }
        }
        #expect(outcome.failure == nil, "an open failed: \(String(describing: outcome.failure))")
        #expect(outcome.successes == 48)
    }

    /// A store opened outside the funnel can race one opened inside it, and the
    /// racing pair does not have to live in the same module: a test target links
    /// its package *and* Persistence into one process, so an unguarded open in
    /// any package's tests races the guarded opens in the same binary. The scan
    /// therefore walks every package's `Sources` **and** `Tests`, not just this
    /// package's product sources — the narrower scan this replaced was green
    /// while an unguarded open sat in this very test binary.
    @Test("no swift file in any package opens a store outside the funnel")
    func funnelIsTheOnlyOpener() throws {
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PersistenceTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // Persistence (package)
            .deletingLastPathComponent()   // Packages
        // Both of these are assembled at runtime so that this scanner is neither
        // its own offender nor accidentally self-exempt: the literals never
        // appear in this file.
        let needle = "ModelContainer" + "("
        let funnelMarker = "model-store-funnel:" + " declaring file"

        let roots = try #require(
            try? FileManager.default.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)
        ).flatMap { package in
            ["Sources", "Tests"].map { package.appending(path: $0, directoryHint: .isDirectory) }
        }
        var offenders: [String] = []
        var scanned = 0
        var exempted: [String] = []
        for root in roots {
            guard let files = FileManager.default
                .enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in files where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8)
                // Inside the file that declares the funnel, the direct call is
                // the whole point. Exempting the declaring *type* by marker
                // rather than by filename keeps the guard honest if the funnel
                // is ever extracted to a file of its own.
                guard !source.contains(funnelMarker) else {
                    exempted.append(url.lastPathComponent)
                    continue
                }
                scanned += 1
                for (number, line) in source.components(separatedBy: .newlines).enumerated() {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    // Comments may name the API while explaining the rule.
                    guard !code.hasPrefix("//"), !code.hasPrefix("*") else { continue }
                    guard code.contains(needle) else { continue }
                    offenders.append(
                        "\(url.deletingLastPathComponent().lastPathComponent)/"
                        + "\(url.lastPathComponent):\(number + 1): \(code)"
                    )
                }
            }
        }
        #expect(scanned > 100, "found only \(scanned) swift files under \(packages.path) — scan is broken")
        #expect(exempted.count == 1, "exactly one file may declare the funnel; found \(exempted)")
        #expect(offenders.isEmpty, "open these through ModelStoreOpener: \(offenders)")
    }

    // MARK: - The storm harness reports, it does not hang

    /// The funnel's worst-case failure is a deadlock inside a store open, and a
    /// deadlocked *thread* cannot be rescued by `.timeLimit`, which cancels a
    /// task. Both waits in ``runStorm`` therefore carry a deadline — and these
    /// two tests exist so that removing either one turns red instead of turning
    /// the whole run into a silent hang.
    ///
    /// Here the gate deadline is the one under test: one of two threads is
    /// never released, so it can only reach ``runStorm``'s join by timing out
    /// of its own gate wait. The storm runs on a thread of its own, so an
    /// unbounded wait fails the `#require` below rather than parking the test.
    @Test("a thread that is never released stops waiting instead of parking forever", .timeLimit(.minutes(1)))
    func gateWaitIsBounded() throws {
        let outcome = OpenOutcome()
        let returned = completesWithin(20) {
            outcome.record(
                runStorm(threads: 2, releases: 1, gateDeadline: 0.5, joinDeadline: 10) { _ in
                    outcome.recordSuccess()
                }
            )
        }
        try #require(returned, "runStorm never returned within 20s — a wait inside it is unbounded")
        #expect(
            outcome.stormOutcome == .allThreadsFinished,
            "the unreleased thread never left its gate wait — that wait is unbounded"
        )
        #expect(outcome.successes == 1, "only the released thread should have run the body")
    }

    /// Here the join deadline is the one under test: the unreleased thread
    /// cannot signal until its own (deliberately long) gate deadline expires,
    /// so a bounded join must give up first and *report* the outstanding
    /// thread. An unbounded join would instead block until the gate expired and
    /// report success.
    @Test("the join gives up on time and names the unfinished threads", .timeLimit(.minutes(1)))
    func joinWaitIsBounded() throws {
        let outcome = OpenOutcome()
        let returned = completesWithin(20) {
            outcome.record(
                runStorm(threads: 2, releases: 1, gateDeadline: 8, joinDeadline: 0.5) { _ in
                    outcome.recordSuccess()
                }
            )
        }
        try #require(returned, "runStorm never returned within 20s — a wait inside it is unbounded")
        #expect(
            outcome.stormOutcome == .timedOut(unfinished: 1),
            "the join did not give up on its deadline — that wait is unbounded"
        )
    }
}

// MARK: - Helpers

/// Starts `threads` real threads, parks them on a gate, then releases all of
/// them at once so the opens genuinely overlap. Returns once every thread has
/// finished.
///
/// Every wait carries a deadline. The change under test holds a process-wide
/// lock across a store open, so its worst-case failure is a deadlock — and an
/// unbounded `DispatchSemaphore.wait()` in a synchronous test body cannot be
/// rescued by `.timeLimit`, which cancels a task rather than interrupting a
/// blocked thread. A bounded wait reports that failure instead of hanging the
/// run forever.
private func releaseTogether(
    threads: Int,
    deadline: TimeInterval = 20,
    _ body: @escaping @Sendable (Int) -> Void
) throws {
    let outcome = runStorm(
        threads: threads,
        releases: threads,
        gateDeadline: deadline,
        joinDeadline: deadline,
        body
    )
    try #require(
        outcome == .allThreadsFinished,
        "a storm thread did not finish within \(deadline)s — the store-open lock may be deadlocked"
    )
}

/// How a storm ended.
private enum StormOutcome: Equatable {
    /// Every thread ran to completion and was joined.
    case allThreadsFinished
    /// The join gave up with this many threads still outstanding.
    case timedOut(unfinished: Int)
}

/// Starts `threads` real threads parked on a gate, releases `releases` of them
/// at once, and joins them — returning what happened rather than asserting, so
/// that the deadlines themselves can be tested.
///
/// `releases < threads` is a deliberate mismatch used only by the tests that
/// pin the deadlines: it leaves a thread parked on the gate, which is exactly
/// the shape an unbounded wait turns into a permanent hang.
private func runStorm(
    threads: Int,
    releases: Int,
    gateDeadline: TimeInterval,
    joinDeadline: TimeInterval,
    _ body: @escaping @Sendable (Int) -> Void
) -> StormOutcome {
    let gate = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    for index in 0..<threads {
        let thread = Thread {
            // A missed release skips the work rather than parking this thread
            // forever; the success count in the caller then fails the test.
            if gate.wait(timeout: .now() + gateDeadline) == .success {
                body(index)
            }
            finished.signal()
        }
        thread.stackSize = 1 << 20
        thread.start()
    }
    // Let every thread reach the gate before any of them is released.
    Thread.sleep(forTimeInterval: 0.02)
    for _ in 0..<releases { gate.signal() }
    var joined = 0
    while joined < threads {
        guard finished.wait(timeout: .now() + joinDeadline) == .success else { break }
        joined += 1
    }
    guard joined < threads else { return .allThreadsFinished }
    // Give up on the join, but never leave a thread parked past the end of the
    // test: release the gate for anything still waiting and drain it, bounded.
    for _ in 0..<max(0, threads - releases) { gate.signal() }
    for _ in joined..<threads {
        _ = finished.wait(timeout: .now() + gateDeadline + joinDeadline + 5)
    }
    return .timedOut(unfinished: threads - joined)
}

/// Runs `work` on its own thread and waits `deadline` for it to return.
///
/// - Returns: `true` if `work` returned in time. This is what lets a test
///   *fail* on an unbounded wait inside `work` instead of hanging the whole
///   run: the blocked thread is not the test's thread.
private func completesWithin(
    _ deadline: TimeInterval,
    _ work: @escaping @Sendable () -> Void
) -> Bool {
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        work()
        done.signal()
    }
    thread.stackSize = 1 << 20
    thread.start()
    return done.wait(timeout: .now() + deadline) == .success
}

/// Collects results from the storm threads.
///
/// concurrency-invariant: every access to `errors`/`succeeded`/`storm` is taken
/// under `lock`; no other state is shared.
private final class OpenOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [any Error] = []
    private var succeeded = 0
    private var storm: StormOutcome?

    func record(_ error: any Error) {
        lock.lock()
        errors.append(error)
        lock.unlock()
    }

    func record(_ outcome: StormOutcome) {
        lock.lock()
        storm = outcome
        lock.unlock()
    }

    var stormOutcome: StormOutcome? {
        lock.lock()
        defer { lock.unlock() }
        return storm
    }

    func recordSuccess() {
        lock.lock()
        succeeded += 1
        lock.unlock()
    }

    var failure: (any Error)? {
        lock.lock()
        defer { lock.unlock() }
        return errors.first
    }

    var successes: Int {
        lock.lock()
        defer { lock.unlock() }
        return succeeded
    }
}
