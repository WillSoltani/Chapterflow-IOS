import Foundation
import Testing
@testable import Persistence

// MARK: - Fakes

/// A store that can do the things a real one does on a bad day.
private final class FakeOutboxStorage: ExtensionOutboxStorage, @unchecked Sendable {
    enum Behavior {
        /// Keeps what it is given.
        case keeps
        /// Reports the write as persisted and keeps nothing — the shape of a
        /// suite that accepted a `set` the process was killed before flushing.
        case acceptsAndLoses
        /// Reports the write as not persisted.
        case refuses
        /// Cannot be addressed at all.
        case unavailable
    }

    private let lock = NSLock()
    private var data: Data?
    private let behavior: Behavior
    private(set) var writeCount = 0

    init(_ behavior: Behavior = .keeps) { self.behavior = behavior }

    var isAvailable: Bool { behavior != .unavailable }

    func readOutboxData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    func writeOutboxData(_ newData: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        writeCount += 1
        switch behavior {
        case .keeps: data = newData; return true
        case .acceptsAndLoses: return true
        case .refuses: return false
        case .unavailable: return false
        }
    }

    func removeOutboxData() {
        lock.lock(); defer { lock.unlock() }
        data = nil
    }
}

// MARK: - ExtensionCaptureTests

/// WP-EXT-01 — what a Share/Action capture has to be true about before the
/// extension is allowed to tell the reader it was saved.
///
/// Two claims are under test. The first is durability: the extension may show
/// "Saved" only once the row is in the App Group outbox and a re-read found it
/// there. The second is attribution: the row says which account captured it, or
/// says explicitly that nobody could be named — never nothing at all, because a
/// row carrying nothing is a row the next sign-in can quietly claim.
@Suite("Extension capture")
struct ExtensionCaptureTests {

    // MARK: - Helpers

    private static let subjectA = "cognito-subject-a"
    private static let subjectB = "cognito-subject-b"

    private var fingerprintA: String { AccountFingerprint.of(accountSubject: Self.subjectA) }
    private var fingerprintB: String { AccountFingerprint.of(accountSubject: Self.subjectB) }

    private func makeSuite() -> (ExtensionOutbox, UserDefaults) {
        let name = "test.capture.\(UUID().uuidString)"
        return (ExtensionOutbox(suiteName: name), UserDefaults(suiteName: name)!)
    }

    private func stagedJSON(_ defaults: UserDefaults) throws -> [[String: Any]] {
        let data = try #require(defaults.data(forKey: ExtensionOutbox.outboxKey))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    private func capture(
        id: String = UUID().uuidString,
        text: String = "a passage the reader kept",
        attribution: CaptureAttribution
    ) -> PendingExtensionItem {
        PendingExtensionItem(id: id, kind: .text, text: text, attribution: attribution)
    }

    // MARK: - Attribution

    @Test("a staged row names the account that captured it")
    func stagedRowCarriesAttribution() throws {
        let (outbox, defaults) = makeSuite()
        let outcome = outbox.commit(
            capture(text: "captured while A was signed in", attribution: .account(fingerprint: fingerprintA))
        )
        #expect(outcome == .committed)

        let rows = try stagedJSON(defaults)
        #expect(rows.count == 1)
        // Without this an importer has no ground on which to refuse account B.
        let attribution = try #require(rows[0]["attribution"] as? [String: Any])
        #expect(attribution["kind"] as? String == CaptureAttribution.Wire.account)
        #expect(attribution["accountFingerprint"] as? String == fingerprintA)
        #expect(rows[0]["schemaVersion"] as? Int == ExtensionCaptureSchema.currentVersion)
    }

    @Test("a capture nobody could be named for says so, and says why")
    func unattributedRowStatesItsReason() throws {
        for reason in UnattributedCaptureReason.allCases {
            let (outbox, defaults) = makeSuite()
            #expect(outbox.commit(capture(attribution: .unattributed(reason))) == .committed)

            let attribution = try #require(try stagedJSON(defaults)[0]["attribution"] as? [String: Any])
            #expect(attribution["kind"] as? String == CaptureAttribution.Wire.unattributed)
            #expect(attribution["reason"] as? String == reason.rawValue)
            // And it is not, under any reading, an account.
            #expect(outbox.readAll()[0].attribution == .unattributed(reason))
        }
    }

    @Test("a capture staged under A still names A after B signs in")
    func attributionSurvivesAnAccountSwitch() {
        let (outbox, _) = makeSuite()
        #expect(
            outbox.commit(capture(text: "A's passage", attribution: .account(fingerprint: fingerprintA)))
                == .committed
        )
        // Signing out and in changes nothing about a row already staged; the
        // outbox is not account-namespaced, which is exactly why the row has to
        // carry the account itself.
        #expect(
            outbox.commit(capture(text: "B's passage", attribution: .account(fingerprint: fingerprintB)))
                == .committed
        )

        let rows = outbox.readAll()
        #expect(rows.count == 2)
        #expect(rows[0].attribution == .account(fingerprint: fingerprintA))
        #expect(rows[1].attribution == .account(fingerprint: fingerprintB))
        #expect(fingerprintA != fingerprintB)
    }

    @Test("the fingerprint is stable, domain-separated, and does not carry the subject")
    func fingerprintIsOneWayAndStable() {
        #expect(fingerprintA == AccountFingerprint.of(accountSubject: Self.subjectA))
        #expect(fingerprintA.count == 64)
        #expect(!fingerprintA.contains(Self.subjectA))
        // Domain separation: the digest is not a bare SHA-256 of the subject,
        // so it cannot be replayed against another use of the same identifier.
        #expect(fingerprintA != AccountFingerprint.of(accountSubject: AccountFingerprint.domain))
    }

    // MARK: - Repeated action

    @Test("tapping save twice on one capture stages one row")
    func repeatedSaveStagesOneRow() {
        let (outbox, _) = makeSuite()
        let one = capture(text: "one passage, two taps", attribution: .unattributed(.noStoredSession))
        #expect(outbox.commit(one) == .committed)
        #expect(outbox.commit(one) == .alreadyCommitted)

        // One unit of the reader's work is one staged row — and the second tap
        // is still reported as staged, because it is.
        #expect(outbox.readAll().count == 1)
    }

    // MARK: - Durable truth

    @Test("a write the store did not keep is never reported as saved")
    func lostWriteIsNotCommitted() {
        let storage = FakeOutboxStorage(.acceptsAndLoses)
        let outbox = ExtensionOutbox(storage: storage)

        let outcome = outbox.commit(capture(attribution: .unattributed(.noStoredSession)))
        #expect(outcome == .notCommitted(.notReadableBack))
        #expect(storage.writeCount == 1)
        #expect(outbox.readAll().isEmpty)
    }

    @Test("a store that refuses the write is reported as a refusal")
    func refusedWriteIsNotCommitted() {
        let outbox = ExtensionOutbox(storage: FakeOutboxStorage(.refuses))
        #expect(
            outbox.commit(capture(attribution: .unattributed(.noStoredSession)))
                == .notCommitted(.notReadableBack)
        )
    }

    @Test("an App Group this process cannot address is not an empty one")
    func unavailableStorageIsNotCommitted() {
        let storage = FakeOutboxStorage(.unavailable)
        let outbox = ExtensionOutbox(storage: storage)
        #expect(
            outbox.commit(capture(attribution: .unattributed(.noStoredSession)))
                == .notCommitted(.sharedStorageUnavailable)
        )
        // Nothing was even attempted: unanswerable is reported, not written past.
        #expect(storage.writeCount == 0)
    }

    // MARK: - Bounded work

    @Test("a capture over the row ceiling is refused whole, not shortened")
    func oversizeCaptureIsRefused() {
        let (outbox, _) = makeSuite()
        let huge = String(repeating: "x", count: ExtensionCaptureLimits.maxRowBytes + 1)
        #expect(
            outbox.commit(capture(text: huge, attribution: .unattributed(.noStoredSession)))
                == .notCommitted(.captureTooLarge)
        )
        // Refused means nothing landed — not a truncated copy of the reader's
        // passage sitting in the outbox under their name.
        #expect(outbox.readAll().isEmpty)
    }

    @Test("a full outbox refuses rather than growing without bound")
    func fullOutboxRefuses() {
        let outbox = ExtensionOutbox(storage: FakeOutboxStorage(.keeps))
        for index in 0..<ExtensionCaptureLimits.maxStagedRows {
            #expect(
                outbox.commit(
                    capture(text: "row \(index)", attribution: .unattributed(.noStoredSession))
                ) == .committed
            )
        }
        #expect(
            outbox.commit(capture(attribution: .unattributed(.noStoredSession)))
                == .notCommitted(.outboxFull)
        )
        #expect(outbox.readAll().count == ExtensionCaptureLimits.maxStagedRows)
    }

    // MARK: - Migration

    @Test("a row staged before attribution existed decodes as unattributed, not as anyone")
    func legacyRowIsExplicitlyUnattributed() throws {
        let (outbox, defaults) = makeSuite()
        let legacy = """
        [{"id":"legacy-1","kind":"link","text":"https://example.com/saved-before-the-update",\
        "sourceTitle":"Safari","createdAt":760000000}]
        """
        defaults.set(Data(legacy.utf8), forKey: ExtensionOutbox.outboxKey)

        let rows = outbox.readAll()
        #expect(rows.count == 1)
        // Kept, because the reader was told it was saved …
        #expect(rows[0].text == "https://example.com/saved-before-the-update")
        #expect(rows[0].schemaVersion == ExtensionCaptureSchema.legacyVersion)
        // … and unclaimed, because nothing in it says whose it is.
        #expect(rows[0].attribution == .unattributed(.legacyUnstamped))
    }

    @Test("a new capture beside a legacy row leaves the legacy row alone")
    func legacyRowSurvivesANewCapture() throws {
        let (outbox, defaults) = makeSuite()
        let legacy = """
        [{"id":"legacy-1","kind":"text","text":"older","createdAt":760000000}]
        """
        defaults.set(Data(legacy.utf8), forKey: ExtensionOutbox.outboxKey)
        #expect(outbox.commit(capture(text: "newer", attribution: .account(fingerprint: fingerprintA))) == .committed)

        let rows = outbox.readAll()
        #expect(rows.count == 2)
        #expect(rows[0].attribution == .unattributed(.legacyUnstamped))
        #expect(rows[1].attribution == .account(fingerprint: fingerprintA))
    }

    @Test("an attribution kind this build does not know is not decoded into an account")
    func unknownAttributionKindIsRejected() {
        let future = """
        {"kind":"deviceOwner","accountFingerprint":"beef"}
        """
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(CaptureAttribution.self, from: Data(future.utf8))
        }
    }

    // MARK: - Truthful success in the extensions

    /// The staging call sites, and the files that must not stage at all.
    private static let stagingSources = [
        "ShareExtension/ShareView.swift",
        "ActionExtension/ActionView.swift",
    ]
    private static let nonStagingSources = [
        "ShareExtension/ShareViewController.swift",
        "ActionExtension/ActionViewController.swift",
    ]

    @Test("no extension claims a save the outbox did not confirm")
    func extensionsClaimOnlyConfirmedCaptures() throws {
        for path in Self.stagingSources + Self.nonStagingSources {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            // The fire-and-forget writer could not report a failure, so a
            // caller using it was claiming a save it had not been told about.
            #expect(
                !text.contains("writeToOutbox("),
                "\(path) stages through a writer that cannot report failure"
            )
        }
        for path in Self.stagingSources {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            #expect(
                text.contains("commitToOutbox(") && text.contains("case .committed"),
                "\(path) does not branch on a committed outcome"
            )
            #expect(
                text.contains("case .notCommitted(let failure)"),
                "\(path) does not show the reader a refused write"
            )
        }
        // The Action controller opens the main app. It must do so only on the
        // callback the view makes after a confirmed commit — never on its own.
        let controller = try AppGroupSurfaceGuardTests.source(
            at: "ActionExtension/ActionViewController.swift"
        )
        #expect(!controller.contains("commitToOutbox("))
        #expect(controller.contains("onStaged: { [weak self] query in self?.openApp(query: query) }"))
    }

    // MARK: - Shared-schema drift (CF-014)

    /// The extension targets cannot link this package, so the staged-row
    /// contract is written out twice. This reads both trees and fails when they
    /// disagree — the manual duplication CF-014 named is still there, but it can
    /// no longer drift silently.
    @Test("the extension mirror spells the same staged-row contract as Persistence")
    func sharedWriterMirrorsTheStagedRowContract() throws {
        let mirror = try AppGroupSurfaceGuardTests.source(
            at: "SharedExtensionKit/ExtensionOutboxWriter.swift"
        )
        let session = try AppGroupSurfaceGuardTests.source(
            at: "SharedExtensionKit/ExtensionTokenCheck.swift"
        )
        let owned = try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/ExtensionCapture.swift"
        )

        // The key both sides write, and the one the purge erases.
        #expect(mirror.contains("\"\(ExtensionOutbox.outboxKey)\""))

        // Every row field the app decodes.
        for field in ["id", "kind", "text", "userNote", "sourceTitle", "sourceURL",
                      "createdAt", "schemaVersion", "attribution"] {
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

        // The fingerprint domain. A drift here silently makes every staged row
        // unrecognisable to the account that captured it.
        #expect(session.contains("\"\(AccountFingerprint.domain)\""))
        #expect(owned.contains("\"\(AccountFingerprint.domain)\""))

        // And the mirror confirms by re-read rather than by the write's return.
        #expect(mirror.contains("ExtensionCaptureCommit"))
        #expect(mirror.contains("readStagedItems(fresh)"))
    }

    /// The mirrored row has to decode with the app's own type — the guard above
    /// reads source, this one exercises the bytes.
    @Test("the wire shape the mirror writes decodes as a PendingExtensionItem")
    func mirroredWireShapeDecodes() throws {
        let wire = """
        [{"id":"cap-1","kind":"askQuery","text":"why does this work?",\
        "sourceTitle":"Safari","createdAt":760000000,"schemaVersion":2,\
        "attribution":{"kind":"account","accountFingerprint":"\(fingerprintA)"}},
        {"id":"cap-2","kind":"link","text":"https://example.com","createdAt":760000001,\
        "schemaVersion":2,"attribution":{"kind":"unattributed","reason":"noStoredSession"}}]
        """
        let rows = try JSONDecoder().decode([PendingExtensionItem].self, from: Data(wire.utf8))
        #expect(rows.count == 2)
        #expect(rows[0].kind == .askQuery)
        #expect(rows[0].attribution == .account(fingerprint: fingerprintA))
        #expect(rows[1].attribution == .unattributed(.noStoredSession))
    }
}
