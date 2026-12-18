import Foundation
import Testing
@testable import SharedExtensionKit

/// WP-EXT-01 — the writer that runs on a device.
///
/// `commitToOutbox` is the whole of the extension's durability claim: the Share
/// and Action screens say "Saved" on `committed` and show a refusal on anything
/// else. These tests execute THAT function, compiled from the same file the
/// Xcode extension targets compile, rather than the Persistence implementation
/// it mirrors.
@Suite("Extension outbox writer")
struct ExtensionOutboxWriterTests {

    // MARK: - The claim

    @Test("a committed capture is in the store and reads back as what was staged")
    func committedCaptureIsReadableBack() throws {
        let storage = RecordingOutboxStorage(.keeps)
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: storage) == .committed)

        let rows = try #require(StagedRowFixture.rows(in: storage))
        #expect(rows.count == 1)
        #expect(rows[0] == item)
    }

    @Test("a second capture is appended, not written over the first")
    func secondCaptureIsAppended() throws {
        let storage = RecordingOutboxStorage(.keeps)
        let first = StagedRowFixture.item(id: "capture-1", text: "first")
        let second = StagedRowFixture.item(id: "capture-2", text: "second")

        #expect(commitToOutbox(first, into: storage) == .committed)
        #expect(commitToOutbox(second, into: storage) == .committed)

        let rows = try #require(StagedRowFixture.rows(in: storage))
        #expect(rows.map(\.id) == ["capture-1", "capture-2"])
    }

    // MARK: - The crash window

    /// The window this whole design exists for: the process is killed between
    /// the write being accepted and the bytes being there to read.
    ///
    /// An extension is jetsammed without notice, and `set` returning is not
    /// evidence of anything. A writer that trusted the write's return value
    /// would tell the reader "Saved" here — the reader dismisses the sheet, and
    /// the capture never existed.
    @Test("a write the store accepted and did not keep is not a save")
    func acceptedButLostWriteIsNotCommitted() {
        let storage = RecordingOutboxStorage(.acceptsAndLoses)

        let outcome = commitToOutbox(StagedRowFixture.item(), into: storage)

        #expect(outcome == .notCommitted(.notReadableBack))
        #expect(outcome != .committed)
        #expect(storage.writeCount == 1)
        #expect(storage.currentData == nil)
    }

    @Test("a store that refuses the write is a refusal, not a save")
    func refusedWriteIsNotCommitted() {
        let storage = RecordingOutboxStorage(.refuses)

        #expect(commitToOutbox(StagedRowFixture.item(), into: storage)
                == .notCommitted(.notReadableBack))
        #expect(storage.currentData == nil)
    }

    @Test("a store this process cannot open is unanswerable, and nothing is claimed")
    func unavailableStorageIsRefused() {
        let storage = RecordingOutboxStorage(.unavailable)

        #expect(commitToOutbox(StagedRowFixture.item(), into: storage)
                == .notCommitted(.sharedStorageUnavailable))
        #expect(storage.writeCount == 0)
    }

    // MARK: - Rows already staged

    /// One capture is one row, however many times it is offered.
    ///
    /// The row count is the claim, and it is unchanged: the id is the unit of
    /// work, so a second offer replaces the staged row rather than staging a
    /// second one. What changed in WP-EXT-01 round 4 is the write count. This
    /// asked for ONE write across two commits, because the second commit
    /// short-circuited on finding the row — and that short-circuit is the
    /// defect: a commit takes the write before it can confirm it, so a refusal
    /// leaves its row behind too, and "Try Again" reported a save that had just
    /// been declined without re-running either step. A restage is written and
    /// confirmed like anything else now, so the store is asked twice.
    /// `OutboxRetryTests` is where that is proved to matter.
    @Test("staging the same capture twice is the same unit of work, staged once")
    func repeatedCaptureIsRecognised() throws {
        let storage = RecordingOutboxStorage(.keeps)
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: storage) == .committed)
        #expect(commitToOutbox(item, into: storage) == .alreadyCommitted)

        #expect(storage.writeCount == 2, "a restage is confirmed on its own write, not on a lookup")
        let rows = try #require(StagedRowFixture.rows(in: storage))
        #expect(rows.count == 1)
        #expect(rows == [item], "the second offer replaced the staged row rather than adding one")
    }

    /// A payload this build cannot decode is not an empty outbox. Treating it
    /// as one would rewrite the whole array and destroy rows somebody was
    /// already told were saved — while reporting this capture as kept.
    @Test("an undecodable payload is refused, and the bytes already there survive")
    func undecodablePayloadIsRefusedWithoutRewriting() {
        let existing = Data("{\"not\":\"an array of rows\"}".utf8)
        let storage = RecordingOutboxStorage(.keeps, seeded: existing)

        #expect(commitToOutbox(StagedRowFixture.item(), into: storage)
                == .notCommitted(.stagedRowsUnreadable))
        #expect(storage.writeCount == 0)
        #expect(storage.currentData == existing)
    }

    // MARK: - Bounds

    @Test("a capture too large for one row is refused whole, and nothing is written")
    func oversizedCaptureIsRefused() {
        let storage = RecordingOutboxStorage(.keeps)
        let huge = String(repeating: "x", count: ExtensionCaptureLimits.maxRowBytes + 1)

        #expect(commitToOutbox(StagedRowFixture.item(text: huge), into: storage)
                == .notCommitted(.captureTooLarge))
        #expect(storage.writeCount == 0)
        #expect(storage.currentData == nil)
    }

    @Test("a full outbox refuses the capture rather than dropping one already staged")
    func fullOutboxIsRefused() throws {
        let full = (0..<ExtensionCaptureLimits.maxStagedRows).map {
            StagedRowFixture.item(id: "staged-\($0)", text: "x")
        }
        let storage = RecordingOutboxStorage(
            .keeps,
            seeded: try JSONEncoder().encode(full)
        )

        #expect(commitToOutbox(StagedRowFixture.item(id: "one-too-many"), into: storage)
                == .notCommitted(.outboxFull))
        #expect(storage.writeCount == 0)
        let rows = try #require(StagedRowFixture.rows(in: storage))
        #expect(rows.count == ExtensionCaptureLimits.maxStagedRows)
    }

    /// The ceiling is on the BYTES this process must hold, not on the row
    /// count: a hundred rows well under the row limit can still exceed it.
    @Test("an outbox whose bytes exceed the ceiling refuses the capture")
    func oversizedOutboxIsRefused() throws {
        // Fill to just under the byte ceiling, so the next row is what crosses
        // it. Grown by measurement rather than by an arithmetic guess: the
        // encoded size of a row is the encoder's business, not the test's.
        let body = String(repeating: "y", count: 32 * 1024)
        var heavy: [ExtensionItem] = []
        var seeded = Data()
        while true {
            let candidate = heavy + [
                StagedRowFixture.item(id: "staged-\(heavy.count)", text: body)
            ]
            let encoded = try JSONEncoder().encode(candidate)
            if encoded.count > ExtensionCaptureLimits.maxOutboxBytes { break }
            heavy = candidate
            seeded = encoded
        }
        #expect(seeded.count <= ExtensionCaptureLimits.maxOutboxBytes)
        // The row ceiling is nowhere near: this proves the byte bound.
        #expect(heavy.count < ExtensionCaptureLimits.maxStagedRows)
        let storage = RecordingOutboxStorage(.keeps, seeded: seeded)

        #expect(commitToOutbox(StagedRowFixture.item(id: "over-the-ceiling", text: body),
                               into: storage) == .notCommitted(.outboxTooLarge))
        #expect(storage.writeCount == 0)
        #expect(storage.currentData == seeded)
    }

    // MARK: - The row that reaches the app

    @Test("a staged row carries the schema version and attribution the app decodes")
    func stagedRowCarriesAttribution() throws {
        let storage = RecordingOutboxStorage(.keeps)
        let item = StagedRowFixture.item()

        #expect(commitToOutbox(item, into: storage) == .committed)

        let payload = try #require(storage.currentData)
        let json = try #require(
            try JSONSerialization.jsonObject(with: payload) as? [[String: Any]]
        )
        #expect(json.count == 1)
        #expect(json[0]["schemaVersion"] as? Int == ExtensionCaptureSchema.currentVersion)
        let attribution = try #require(json[0]["attribution"] as? [String: Any])
        #expect(attribution["kind"] as? String == CaptureAttribution.Wire.account)
        #expect(attribution["accountFingerprint"] as? String == StagedRowFixture.fingerprint)
    }

    /// A row staged before attribution existed decodes as explicitly
    /// unattributed rather than throwing — and throwing here throws for the
    /// WHOLE array, which is how a build would rewrite away every legacy row
    /// while reporting the new capture saved.
    @Test("a legacy row without attribution still decodes, and a commit keeps it")
    func legacyRowSurvivesACommit() throws {
        let legacy = Data("""
        [{"id":"legacy-1","kind":"text","text":"kept before attribution existed",\
        "createdAt":760000000}]
        """.utf8)
        let storage = RecordingOutboxStorage(.keeps, seeded: legacy)

        #expect(commitToOutbox(StagedRowFixture.item(), into: storage) == .committed)

        let rows = try #require(StagedRowFixture.rows(in: storage))
        #expect(rows.count == 2)
        #expect(rows[0].id == "legacy-1")
        #expect(rows[0].schemaVersion == ExtensionCaptureSchema.legacyVersion)
        #expect(rows[0].attribution == .unattributed(.legacyUnstamped))
    }
}
