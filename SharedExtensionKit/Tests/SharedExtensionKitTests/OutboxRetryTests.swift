import Foundation
import Testing
@testable import SharedExtensionKit

/// What "Try Again" is allowed to say.
///
/// A capture can be refused after the row has already reached the store: the
/// write is taken, the read-back hands back something that is not the capture,
/// and the reader is correctly told it was not saved. The row is still there.
/// A retry that answers on the row's PRESENCE reports a save that this writer
/// declined a moment earlier — the same refusal, re-labelled, with nothing
/// re-checked and the bad row left where it was.
///
/// So there is no short-circuit left to take: a retry runs the whole path a
/// first attempt runs — write, then confirm — and the capture's id makes that
/// idempotent, replacing the staged row rather than staging a second one. It
/// may report a save only where THIS attempt wrote and confirmed the row, and
/// a torn row a refused attempt left behind is repaired by the retry rather
/// than stepped over.
@Suite("Extension outbox retry")
struct OutboxRetryTests {

    /// The sequence exactly: commit, confirm fails, "Try Again".
    @Test("a retry does not claim the save the confirmation had just refused")
    func retryAfterARefusedConfirmationIsNotASave() {
        let storage = MangledReadbackStorage { row in
            var mangled = row
            mangled.text += " (and something else)"
            return mangled
        }
        let item = StagedRowFixture.item()

        // The first tap. The write is taken; the read-back is not the capture.
        #expect(commitToOutbox(item, into: storage) == .notCommitted(.notReadableBack))

        // "Try Again" — same capture, same id, and the row is in the store.
        // That presence is the whole of what a short-circuit can see.
        let retry = commitToOutbox(item, into: storage)

        #expect(
            retry == .notCommitted(.notReadableBack),
            """
            The first attempt refused because the store handed back a row that was not \
            the capture. The retry returned \(retry): the reader is told "Saved" for the \
            row this writer could not confirm a moment earlier.
            """
        )
        #expect(retry != .alreadyCommitted, "a retry claimed a save the confirm had refused")
        #expect(retry != .committed, "a retry claimed a save the confirm had refused")
    }

    /// And for every field, not just the one above — driven off the same list
    /// `OutboxConfirmationTests` proves complete, so a field added to the row
    /// is covered on the retry path the day it is added.
    @Test("a retry re-runs the confirmation for every field a store can change")
    func retryConfirmsEveryFieldTheRowCarries() {
        for mangle in OutboxConfirmationTests.mangles {
            let storage = MangledReadbackStorage(mangle: mangle.apply)
            let item = StagedRowFixture.item()
            #expect(commitToOutbox(item, into: storage) == .notCommitted(.notReadableBack))

            let retry = commitToOutbox(item, into: storage)

            #expect(
                retry == .notCommitted(.notReadableBack),
                """
                A store that changed `\(mangle.key.stringValue)` refused the first \
                attempt and returned \(retry) on the retry.
                """
            )
            #expect(retry != .alreadyCommitted, "retry claimed \(mangle.key.stringValue)")
        }
    }

    /// The refusal is not lossy: what the refused attempt left in the outbox is
    /// repaired by the retry, not stepped over.
    @Test("a retry repairs the torn row the refused attempt left behind")
    func retryRepairsTheTornRow() throws {
        let storage = TearingOnceStorage()
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: storage) == .notCommitted(.notReadableBack))
        let torn = try #require(StagedRowFixture.rows(inBytes: storage.currentData))
        #expect(torn.count == 1)
        #expect(torn[0].id == item.id, "the torn row is under the capture's id")
        #expect(torn[0] != item, "the torn row is not the capture")

        let retry = commitToOutbox(item, into: storage)

        #expect(
            retry == .alreadyCommitted,
            """
            The store keeps writes whole now, so the retry had every ground to put the \
            capture right and confirm it. It returned \(retry).
            """
        )
        let repaired = try #require(StagedRowFixture.rows(inBytes: storage.currentData))
        #expect(
            repaired == [item],
            """
            The retry reported on the outbox without repairing it: it still holds \
            \(repaired) rather than the capture the reader was told about.
            """
        )
    }

    /// A retry over a store that keeps nothing stays a refusal — the fix above
    /// does not turn "there is no row" into a save either.
    @Test("a retry through a store that keeps nothing is refused again")
    func retryThroughALosingStoreIsRefusedAgain() {
        let storage = RecordingOutboxStorage(.acceptsAndLoses)
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: storage) == .notCommitted(.notReadableBack))
        #expect(commitToOutbox(item, into: storage) == .notCommitted(.notReadableBack))
        #expect(storage.currentData == nil)
    }

    /// And the healthy retry still answers: a capture whose row IS in the store,
    /// whole, is reported as already staged rather than staged twice.
    @Test("a retry over a row that confirms reports it staged, once")
    func retryOverAConfirmingRowIsAlreadyCommitted() throws {
        let storage = RecordingOutboxStorage(.keeps)
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: storage) == .committed)
        #expect(commitToOutbox(item, into: storage) == .alreadyCommitted)

        let rows = try #require(StagedRowFixture.rows(in: storage))
        #expect(rows == [item])
    }
}
