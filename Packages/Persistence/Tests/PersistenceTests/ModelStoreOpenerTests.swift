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
            releaseTogether(threads: 12) { _ in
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
            releaseTogether(threads: 12) { index in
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

    /// A store opened outside the funnel can race one opened inside it, so the
    /// funnel only holds while it stays the sole opener in the package.
    @Test("no source file opens a store outside the funnel")
    func funnelIsTheOnlyOpener() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PersistenceTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // Persistence (package)
            .appending(path: "Sources", directoryHint: .isDirectory)
            .appending(path: "Persistence", directoryHint: .isDirectory)

        let files = try #require(
            FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        )
        var offenders: [String] = []
        var scanned = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            scanned += 1
            // Inside the funnel the direct call is the whole point.
            guard url.lastPathComponent != "SwiftDataStack.swift" else { continue }
            for (number, line) in try String(contentsOf: url, encoding: .utf8)
                .components(separatedBy: .newlines).enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                // Comments may name the API while explaining the rule.
                guard !code.hasPrefix("//"), !code.hasPrefix("*") else { continue }
                guard code.contains("ModelContainer(") else { continue }
                offenders.append("\(url.lastPathComponent):\(number + 1): \(code)")
            }
        }
        #expect(scanned > 0, "found no Persistence sources to scan at \(sources.path)")
        #expect(offenders.isEmpty, "open these through ModelStoreOpener: \(offenders)")
    }
}

// MARK: - Helpers

/// Starts `threads` real threads, parks them on a gate, then releases all of
/// them at once so the opens genuinely overlap. Returns once every thread has
/// finished.
private func releaseTogether(threads: Int, _ body: @escaping @Sendable (Int) -> Void) {
    let gate = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    for index in 0..<threads {
        let thread = Thread {
            gate.wait()
            body(index)
            finished.signal()
        }
        thread.stackSize = 1 << 20
        thread.start()
    }
    // Let every thread reach the gate before any of them is released.
    Thread.sleep(forTimeInterval: 0.02)
    for _ in 0..<threads { gate.signal() }
    for _ in 0..<threads { finished.wait() }
}

/// Collects results from the storm threads.
///
/// concurrency-invariant: every access to `errors`/`succeeded` is taken under
/// `lock`; no other state is shared.
private final class OpenOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [any Error] = []
    private var succeeded = 0

    func record(_ error: any Error) {
        lock.lock()
        errors.append(error)
        lock.unlock()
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
