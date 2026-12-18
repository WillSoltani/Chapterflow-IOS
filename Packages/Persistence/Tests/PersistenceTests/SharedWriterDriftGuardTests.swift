import Foundation
import Testing
@testable import Persistence

// MARK: - Shared-schema drift (CF-014)

/// The extension targets cannot link this package, so the staged-row contract
/// is written out twice: here, and in `SharedExtensionKit/ExtensionOutboxWriter.swift`.
/// These tests read both trees and fail when they disagree — the manual
/// duplication CF-014 named is still there, but it can no longer drift
/// silently.
///
/// Read what a textual guard is worth before trusting one. It is a floor: it
/// proves the two files SPELL the same things, never that they DO the same
/// thing. This one passed for as long as the two confirm checks disagreed about
/// which fields a committed row has to match, which is why the shipping writer
/// is now executed by `SharedExtensionKitTests` and this package's writer by
/// `ExtensionOutboxConfirmationTests`. The guard is what carries the wire
/// contract across the tree boundary; the behaviour is proved by running both.
@Suite("Shared writer drift guard")
struct SharedWriterDriftGuardTests {

    private func mirrorSource() throws -> String {
        try AppGroupSurfaceGuardTests.source(at: "SharedExtensionKit/ExtensionOutboxWriter.swift")
    }

    private func outboxSource() throws -> String {
        try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/ExtensionOutbox.swift"
        )
    }

    @Test("the extension mirror spells the same staged-row contract as Persistence")
    func sharedWriterMirrorsTheStagedRowContract() throws {
        let mirror = try mirrorSource()
        let owned = try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/ExtensionCapture.swift"
        )

        // The key both sides write, and the one the purge erases.
        #expect(mirror.contains("\"\(ExtensionOutbox.outboxKey)\""))

        // Every row field the app decodes — driven off the row's own keys, so
        // a field added here is required of the mirror without anyone
        // remembering to add it to a list.
        #expect(!PendingExtensionItem.CodingKeys.allCases.isEmpty)
        for field in PendingExtensionItem.CodingKeys.allCases.map(\.stringValue) {
            #expect(mirror.contains("var \(field)"), "the mirror has no \(field)")
        }

        // Every kind. A kind added here without a mirror is a row the app
        // cannot decode; one added there is a row it does not expect.
        for kind in PendingExtensionItem.Kind.allCases {
            #expect(mirror.contains("case \(kind.rawValue)"), "the mirror has no \(kind.rawValue)")
        }

        // The attribution wire shape, discriminators and reasons.
        #expect(mirror.contains("\"\(CaptureAttribution.Wire.account)\""))
        #expect(mirror.contains("\"\(CaptureAttribution.Wire.unattributed)\""))
        #expect(mirror.contains("case kind, accountFingerprint, reason"))
        for reason in UnattributedCaptureReason.allCases {
            #expect(mirror.contains("case \(reason.rawValue)"), "the mirror has no \(reason.rawValue)")
        }
        for failure in ExtensionCaptureFailure.allCases {
            #expect(mirror.contains("case \(failure.rawValue)"), "the mirror has no \(failure.rawValue)")
        }

        // The schema version and the ceilings.
        #expect(mirror.contains("currentVersion = \(ExtensionCaptureSchema.currentVersion)"))
        #expect(owned.contains("currentVersion = \(ExtensionCaptureSchema.currentVersion)"))
        #expect(mirror.contains("maxRowBytes = 64 * 1024"))
        #expect(owned.contains("maxRowBytes = 64 * 1024"))
        #expect(mirror.contains("maxStagedRows = \(ExtensionCaptureLimits.maxStagedRows)"))
        #expect(owned.contains("maxStagedRows = \(ExtensionCaptureLimits.maxStagedRows)"))

        #expect(mirror.contains("maxOutboxBytes = 1024 * 1024"))
        #expect(owned.contains("maxOutboxBytes = 1024 * 1024"))
        #expect(mirror.contains("legacyVersion = \(ExtensionCaptureSchema.legacyVersion)"))
        #expect(owned.contains("legacyVersion = \(ExtensionCaptureSchema.legacyVersion)"))
    }

    @Test("both trees spell the same tolerant decode, statement for statement")
    func sharedWriterMirrorsTheTolerantDecode() throws {
        let mirror = try mirrorSource()

        // The tolerant decode, statement for statement. The mirror is the ONLY
        // writer that runs in production, and a synthesised decoder there
        // applies no property default: a row staged before attribution existed
        // throws, the whole array throws with it, and the next capture writes
        // over every one of them while reporting itself saved. The behaviour is
        // proved on this side by `legacyRowIsExplicitlyUnattributed`; this is
        // what carries it across the tree boundary.
        let decoded = try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/PendingExtensionItem.swift"
        )
        for statement in [
            "id = try container.decode(String.self, forKey: .id)",
            "kind = try container.decode(Kind.self, forKey: .kind)",
            "text = try container.decode(String.self, forKey: .text)",
            "userNote = try container.decodeIfPresent(String.self, forKey: .userNote)",
            "sourceTitle = try container.decodeIfPresent(String.self, forKey: .sourceTitle)",
            "sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)",
            "createdAt = try container.decode(Date.self, forKey: .createdAt)",
            "schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)",
            "?? ExtensionCaptureSchema.legacyVersion",
            "attribution = try container.decodeIfPresent(CaptureAttribution.self, forKey: .attribution)",
            "?? .unattributed(.legacyUnstamped)",
        ] {
            #expect(decoded.contains(statement), "Persistence no longer decodes: \(statement)")
            #expect(mirror.contains(statement), "the mirror no longer decodes: \(statement)")
        }
    }

    @Test("neither writer treats an undecodable payload as an empty outbox")
    func neitherWriterRewritesRowsItCannotRead() throws {
        let mirror = try mirrorSource()
        let outbox = try outboxSource()

        // Neither writer may read an undecodable payload as an empty one:
        // both rewrite the WHOLE array, so treating "cannot read" as "nothing
        // there" is how rows already reported saved are destroyed.
        for writer in [mirror, outbox] {
            #expect(!writer.contains("?? []"))
            #expect(writer.contains("case .unreadable"))
            #expect(writer.contains(ExtensionCaptureFailure.stagedRowsUnreadable.rawValue))
        }

        // And both writers confirm by re-reading the store rather than by the
        // return of the write — and compare the WHOLE row when they do.
        //
        // This is where the guard was weakest, and it is worth naming. It used
        // to require only that the mirror MENTIONED a re-read. Both files did,
        // and the two confirm checks still disagreed: five named fields in this
        // package, two in the mirror, and `sourceTitle`, `createdAt` and
        // `schemaVersion` on neither. A store that handed back a different row
        // under the same id was therefore a refusal in these tests and a
        // "Saved" on the device. A whole-row comparison has no field list left
        // to drift, and both sides are now proved by EXECUTION as well —
        // `SharedExtensionKitTests/OutboxConfirmationTests` runs the shipping
        // writer, `ExtensionOutboxConfirmationTests` runs this one.
        #expect(mirror.contains("ExtensionCaptureCommit"))
        #expect(mirror.contains("storage.readStagedItems()"))
        #expect(outbox.contains("readStagedRows()"))
        for writer in [mirror, outbox] {
            #expect(writer.contains("let stored = confirmed.first(where: { $0.id == item.id })"))
            #expect(writer.contains("stored == item"))
            for field in [
                "stored.kind ==", "stored.text ==", "stored.userNote ==",
                "stored.sourceTitle ==", "stored.sourceURL ==", "stored.createdAt ==",
                "stored.schemaVersion ==", "stored.attribution ==",
            ] {
                #expect(
                    !writer.contains(field),
                    "a commit confirms the whole row; a field list is what drifted (\(field))"
                )
            }
        }
    }

    /// Neither writer reports a save on a row's PRESENCE.
    ///
    /// A commit takes the write before it can confirm it, so every refusal
    /// leaves its row in the store — and where the host would not keep the
    /// write, leaves it visible to that process alone. Both writers used to
    /// answer a second attempt on finding that row: the save the first attempt
    /// had declined, re-labelled, with neither the write nor the confirm re-run.
    /// Neither has a short-circuit now; a restaged capture replaces its row by
    /// id and goes through the whole path. The behaviour is proved by execution
    /// on both sides — `SharedExtensionKitTests/OutboxRetryTests` and
    /// `ExtensionOutboxRetryTests` — and this is what stops one tree quietly
    /// getting the short-circuit back.
    @Test("neither writer reports a staged row as a save without confirming it")
    func neitherWriterClaimsOnPresenceAlone() throws {
        for writer in [try mirrorSource(), try outboxSource()] {
            #expect(
                !writer.contains("if items.contains(where: { $0.id == item.id })"),
                "a writer answers a restaged capture on presence alone"
            )
            #expect(
                writer.contains("let restagedIndex = items.firstIndex(where: { $0.id == item.id })")
            )
            #expect(writer.contains("items[restagedIndex] = item"))
            #expect(
                writer.contains("return restagedIndex == nil ? .committed : .alreadyCommitted"),
                "a writer no longer decides the restage outcome after confirming"
            )
        }
    }

    /// The mirror is not merely mirrored — it is EXECUTED.
    ///
    /// It is a source of the `SharedExtensionKit` package next to it, so
    /// `swift test --package-path SharedExtensionKit` runs that exact file
    /// rather than a second implementation of it. A change that drops it from
    /// that target takes the shipping writer back out of test, and fails here.
    @Test("the shipping writer is a source of a target tests can run")
    func shippingWriterIsInATestedTarget() throws {
        let manifest = try AppGroupSurfaceGuardTests.source(at: "SharedExtensionKit/Package.swift")
        #expect(manifest.contains("\"ExtensionOutboxWriter.swift\""))
        #expect(manifest.contains("name: \"SharedExtensionKitTests\""))
    }
}
