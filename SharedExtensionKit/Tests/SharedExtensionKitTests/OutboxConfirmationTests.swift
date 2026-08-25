import Foundation
import Testing
@testable import SharedExtensionKit

/// What a confirmed commit is allowed to mean.
///
/// The extension tells the reader "Saved" on `committed` and nothing else, so
/// `committed` has to mean the row that came back out of the store is the row
/// that went in. It used to mean less than that here: this writer compared the
/// re-read row's `text` and `attribution`, the Persistence implementation it
/// mirrors compared five fields, and the textual drift guard between the two
/// trees could not see the difference. A store that handed back a row with the
/// same id and a different `kind`, note, source or schema version was reported
/// as a save.
@Suite("Extension outbox confirmation")
struct OutboxConfirmationTests {

    /// One field of a staged row, and a store that hands that field back
    /// changed.
    struct FieldMangle: Sendable {
        let key: ExtensionItem.CodingKeys
        let apply: @Sendable (ExtensionItem) -> ExtensionItem
    }

    /// A mangle for every field the row carries.
    ///
    /// Every key, not a sample: the completeness of this list is itself
    /// asserted below, so a field added to `ExtensionItem` fails this suite
    /// until a commit is proved to confirm it.
    static let mangles: [FieldMangle] = [
        FieldMangle(key: .id) { var row = $0; row.id = "some-other-capture"; return row },
        FieldMangle(key: .kind) { var row = $0; row.kind = .link; return row },
        FieldMangle(key: .text) { var row = $0; row.text += " (and something else)"; return row },
        FieldMangle(key: .userNote) { var row = $0; row.userNote = "a note nobody wrote"; return row },
        FieldMangle(key: .sourceTitle) { var row = $0; row.sourceTitle = "Another article"; return row },
        FieldMangle(key: .sourceURL) { var row = $0; row.sourceURL = "https://example.com/other"; return row },
        FieldMangle(key: .createdAt) {
            var row = $0
            row.createdAt = row.createdAt.addingTimeInterval(3600)
            return row
        },
        FieldMangle(key: .schemaVersion) {
            var row = $0
            row.schemaVersion = ExtensionCaptureSchema.legacyVersion
            return row
        },
        FieldMangle(key: .attribution) {
            var row = $0
            row.attribution = .unattributed(.noPublishedIdentity)
            return row
        },
    ]

    @Test("the mangled-field list covers every field a staged row carries")
    func mangleListIsComplete() {
        let covered = Set(Self.mangles.map(\.key.stringValue))
        let all = Set(ExtensionItem.CodingKeys.allCases.map(\.stringValue))
        #expect(covered == all)
        #expect(Self.mangles.count == ExtensionItem.CodingKeys.allCases.count)
    }

    /// The divergence, reproduced field by field.
    ///
    /// Each case writes through a store that keeps the payload and hands back
    /// one field changed. A reader may not be told "Saved" for any of them: what
    /// is in the outbox is not what they captured.
    @Test("a row that comes back changed in any field is not a save")
    func anyChangedFieldRefusesTheCommit() {
        for mangle in Self.mangles {
            let storage = MangledReadbackStorage(mangle: mangle.apply)
            let outcome = commitToOutbox(StagedRowFixture.item(), into: storage)

            #expect(
                outcome == .notCommitted(.notReadableBack),
                """
                A store that changed `\(mangle.key.stringValue)` between the write and \
                the read-back returned \(outcome). The reader would be told "Saved" \
                for a row that is not the one they captured.
                """
            )
            #expect(outcome != .committed, "claimed a save on a changed \(mangle.key.stringValue)")
        }
    }

    /// The store that changes nothing still commits — the check above rejects
    /// altered rows, not every read-back.
    @Test("an untouched row still confirms through the same store")
    func untouchedRowStillCommits() {
        let storage = MangledReadbackStorage { $0 }

        #expect(commitToOutbox(StagedRowFixture.item(), into: storage) == .committed)
    }

    /// The confirm check compares the whole row, including the wall-clock
    /// instant the capture was stamped with, so it has to survive the encode
    /// and decode a commit puts it through. A capture is stamped with `Date()`,
    /// not a round number: if that round trip were lossy, every real save would
    /// report itself refused.
    @Test("a capture stamped with an arbitrary instant still confirms")
    func arbitraryTimestampsRoundTrip() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let stamp = Date(
                timeIntervalSinceReferenceDate: Double.random(in: 0...2_000_000_000,
                                                              using: &generator)
            )
            let storage = RecordingOutboxStorage(.keeps)
            let item = StagedRowFixture.item(createdAt: stamp)

            #expect(
                commitToOutbox(item, into: storage) == .committed,
                "a capture stamped \(stamp.timeIntervalSinceReferenceDate) did not confirm"
            )
        }
        // And the instant a real capture is stamped with.
        let now = RecordingOutboxStorage(.keeps)
        #expect(commitToOutbox(StagedRowFixture.item(createdAt: Date()), into: now) == .committed)
    }
}
