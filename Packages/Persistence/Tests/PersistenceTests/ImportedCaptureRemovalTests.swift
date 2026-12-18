import Foundation
import Testing
@testable import Persistence

// MARK: - CountingDefaults

/// A real `UserDefaults` suite that counts what is asked of it.
///
/// The batched insert's cost is a documented property —
/// "two decodes and one encode for the whole batch, whatever its size" — and
/// until this existed nothing measured it. A red-team replaced
/// ``ImportedCaptureInbox/insert(contentsOf:)`` with a per-capture loop that
/// reproduced the exact four-full-passes-per-capture cost the docstring says
/// was fixed, and every test in Persistence and AppFeature stayed green: the
/// only counting fake in the tree (`ImportFakeStorage`) sits on the OUTBOX side
/// and never sees the inbox at all. Backing the store rather than faking it
/// keeps the measurement over the same code path production runs.
private final class CountingDefaults: UserDefaults {
    private(set) var reads = 0
    private(set) var writes = 0

    override func data(forKey defaultName: String) -> Data? {
        reads += 1
        return super.data(forKey: defaultName)
    }

    override func object(forKey defaultName: String) -> Any? {
        reads += 1
        return super.object(forKey: defaultName)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        writes += 1
        super.set(value, forKey: defaultName)
    }

    func resetCounts() {
        reads = 0
        writes = 0
    }
}

// MARK: - ImportedCaptureRemovalTests

/// The reader's own way out of a full inbox, and the cost ceiling the batched
/// insert is documented to hold to.
///
/// ``ImportedCaptureLimits`` refuses rather than evicts, which is right: nothing
/// may delete one capture to make room for another. But with no removal API at
/// all the ceiling was a wall — once 500 captures were held, every further
/// import failed `.inboxFull`, nothing on any screen could make room, and the
/// captures screen's "Try Again" was a control structurally guaranteed to fail
/// on every tap, forever.
@Suite("Imported capture removal and cost")
struct ImportedCaptureRemovalTests {

    private func makeInbox() -> (ImportedCaptureInbox, UserDefaults) {
        let suite = UserDefaults(suiteName: "test.removal.\(UUID().uuidString)")!
        return (
            ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.ns.")),
            suite
        )
    }

    private func capture(_ id: String, text: String = "a passage") -> ImportedCapture {
        ImportedCapture(
            id: id,
            kind: .text,
            text: text,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            importedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
    }

    // MARK: - Removal

    @Test("a removal is reported only after a re-read no longer finds the capture")
    func removalIsConfirmed() {
        let (inbox, _) = makeInbox()
        #expect(inbox.insert(capture("a")) == .imported)
        #expect(inbox.insert(capture("b")) == .imported)

        #expect(inbox.remove(id: "a") == .removed)

        #expect(!inbox.contains(id: "a"))
        #expect(inbox.contains(id: "b"))
        #expect(inbox.all().map(\.id) == ["b"])
    }

    @Test("removing a capture that is not held writes nothing and says so")
    func removingAnAbsentCaptureIsNotHeld() {
        let (inbox, suite) = makeInbox()
        #expect(inbox.insert(capture("a")) == .imported)
        let before = suite.data(forKey: "account.ns.\(ImportedCaptureInbox.storeKey)")

        #expect(inbox.remove(id: "never-stored") == .notHeld)

        #expect(suite.data(forKey: "account.ns.\(ImportedCaptureInbox.storeKey)") == before)
        #expect(inbox.contains(id: "a"))
    }

    /// The same refusal an insert makes, for the same reason: the rewrite would
    /// take captures this build cannot see with it.
    @Test("a removal from an unreadable inbox is refused, never overwritten")
    func removalFromUnreadableInboxIsRefused() {
        let suite = UserDefaults(suiteName: "test.removal.\(UUID().uuidString)")!
        let key = "account.ns.\(ImportedCaptureInbox.storeKey)"
        suite.set(Data("not a capture list".utf8), forKey: key)
        let inbox = ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.ns."))

        #expect(inbox.remove(id: "a") == .inboxUnreadable)
        #expect(suite.data(forKey: key) == Data("not a capture list".utf8))
    }

    /// The whole point of the seam. Before it, this state had no exit.
    @Test("removing a capture makes room in a full inbox, so the retry can succeed")
    func removalMakesRoomInAFullInbox() {
        let (inbox, _) = makeInbox()
        _ = inbox.insert(contentsOf: (0..<ImportedCaptureLimits.maxCaptures).map { capture("row-\($0)") })
        #expect(inbox.all().count == ImportedCaptureLimits.maxCaptures)
        #expect(inbox.insert(capture("overflow")) == .failed(.inboxFull))

        #expect(inbox.remove(id: "row-0") == .removed)

        #expect(inbox.insert(capture("overflow")) == .imported)
        #expect(inbox.contains(id: "overflow"))
        #expect(inbox.all().count == ImportedCaptureLimits.maxCaptures)
    }

    // MARK: - Retryability

    /// A "Try Again" is only honest where trying again could land differently.
    /// `.inboxUnreadable` re-reads the same undecodable bytes and refuses for
    /// the same reason, so it is the one failure that must not offer one.
    @Test("exactly the failure a retry could never resolve is not retryable")
    func onlyTheUnresolvableFailureIsNotRetryable() {
        #expect(CaptureImportFailure.allCases.filter { !$0.isRetryableNow } == [.inboxUnreadable])
        // Named individually as well, so a new case added to the enum without a
        // decision here is a compile-time switch failure rather than a silent
        // default.
        #expect(CaptureImportFailure.inboxFull.isRetryableNow)
        #expect(CaptureImportFailure.inboxTooLarge.isRetryableNow)
        #expect(CaptureImportFailure.encodingFailed.isRetryableNow)
        #expect(CaptureImportFailure.notReadableBack.isRetryableNow)
        #expect(!CaptureImportFailure.inboxUnreadable.isRetryableNow)
    }

    // MARK: - Cost

    /// The batched insert's documented cost, measured rather than described.
    ///
    /// A per-capture loop makes both counts grow with the batch — which is what
    /// ran on the main actor during a foreground transition, over a value
    /// bounded at 4 MB, and what the batching exists to stop. Bounded and
    /// terminating: two fixed-size batches, no waiting.
    /// A batch big enough that a per-capture cost is unmistakable.
    private static let batchSizeUnderTest = 100

    @Test("a batch insert costs the same store accesses whatever the batch size")
    func batchInsertCostDoesNotGrowWithBatchSize() {
        func cost(_ count: Int) -> (reads: Int, writes: Int) {
            let defaults = CountingDefaults(suiteName: "test.cost.\(UUID().uuidString)")!
            let inbox = ImportedCaptureInbox(
                store: KeyValueStore(defaults: defaults, keyPrefix: "account.ns.")
            )
            let captures = (0..<count).map { capture("cap-\($0)") }
            defaults.resetCounts()
            let outcome = inbox.insert(contentsOf: captures)
            #expect(outcome.count == count)
            #expect(outcome.values.allSatisfy { $0 == .imported })
            return (defaults.reads, defaults.writes)
        }

        let one = cost(1)
        let many = cost(Self.batchSizeUnderTest)

        #expect(many.writes == 1, "one encode and one write for the whole batch")
        #expect(
            many == one,
            """
            A batch of \(Self.batchSizeUnderTest) cost \
            \(many.reads) reads / \(many.writes) writes against \(one.reads)/\(one.writes) \
            for a batch of one. The insert is documented as a fixed number of passes \
            whatever the batch size.
            """
        )
        // An absolute ceiling as well, so the property cannot be held by both
        // sides growing together.
        #expect(many.reads <= 12)
    }
}
