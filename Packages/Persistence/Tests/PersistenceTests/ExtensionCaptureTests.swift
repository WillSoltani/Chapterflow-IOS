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

    /// The bytes the store is holding right now — what a suite would have under
    /// the outbox key.
    var currentData: Data? {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    /// Puts bytes in the store without going through the writer, the way a
    /// build that is no longer running left them there.
    func seed(_ newData: Data) {
        lock.lock(); defer { lock.unlock() }
        data = newData
    }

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

    /// An outbox over a store that keeps what it is given, and the store itself
    /// so a test can read the bytes that were staged or put bytes there.
    ///
    /// The seam, not a real `UserDefaults` suite. Everything asserted through
    /// this helper is a property of the row and of the writer — the wire shape
    /// the main app decodes, the attribution it carries, one staged row per unit
    /// of the reader's work, a legacy row left alone — and none of it is a
    /// property of the host's preferences daemon. Running it against a real
    /// suite made all of it depend on whether THIS machine can persist a
    /// preferences domain, which is a question `AppGroupOutboxStorageTests` asks
    /// directly and answers there.
    private func makeSuite() -> (ExtensionOutbox, FakeOutboxStorage) {
        let storage = FakeOutboxStorage(.keeps)
        return (ExtensionOutbox(storage: storage), storage)
    }

    private func stagedJSON(_ staged: FakeOutboxStorage) throws -> [[String: Any]] {
        let data = try #require(staged.currentData)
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
        let (outbox, staged) = makeSuite()
        let outcome = outbox.commit(
            capture(text: "captured while A was signed in", attribution: .account(fingerprint: fingerprintA))
        )
        #expect(outcome == .committed)

        let rows = try stagedJSON(staged)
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
            let (outbox, staged) = makeSuite()
            #expect(outbox.commit(capture(attribution: .unattributed(reason))) == .committed)

            let attribution = try #require(try stagedJSON(staged)[0]["attribution"] as? [String: Any])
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
        let one = capture(text: "one passage, two taps", attribution: .unattributed(.noPublishedIdentity))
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

        let outcome = outbox.commit(capture(attribution: .unattributed(.noPublishedIdentity)))
        #expect(outcome == .notCommitted(.notReadableBack))
        #expect(storage.writeCount == 1)
        #expect(outbox.readAll().isEmpty)
    }

    @Test("a store that refuses the write is reported as a refusal")
    func refusedWriteIsNotCommitted() {
        let outbox = ExtensionOutbox(storage: FakeOutboxStorage(.refuses))
        #expect(
            outbox.commit(capture(attribution: .unattributed(.noPublishedIdentity)))
                == .notCommitted(.notReadableBack)
        )
    }

    @Test("an App Group this process cannot address is not an empty one")
    func unavailableStorageIsNotCommitted() {
        let storage = FakeOutboxStorage(.unavailable)
        let outbox = ExtensionOutbox(storage: storage)
        #expect(
            outbox.commit(capture(attribution: .unattributed(.noPublishedIdentity)))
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
            outbox.commit(capture(text: huge, attribution: .unattributed(.noPublishedIdentity)))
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
                    capture(text: "row \(index)", attribution: .unattributed(.noPublishedIdentity))
                ) == .committed
            )
        }
        #expect(
            outbox.commit(capture(attribution: .unattributed(.noPublishedIdentity)))
                == .notCommitted(.outboxFull)
        )
        #expect(outbox.readAll().count == ExtensionCaptureLimits.maxStagedRows)
    }

    // MARK: - Migration

    @Test("a row staged before attribution existed decodes as unattributed, not as anyone")
    func legacyRowIsExplicitlyUnattributed() throws {
        let (outbox, staged) = makeSuite()
        let legacy = """
        [{"id":"legacy-1","kind":"link","text":"https://example.com/saved-before-the-update",\
        "sourceTitle":"Safari","createdAt":760000000}]
        """
        staged.seed(Data(legacy.utf8))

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
        let (outbox, staged) = makeSuite()
        let legacy = """
        [{"id":"legacy-1","kind":"text","text":"older","createdAt":760000000}]
        """
        staged.seed(Data(legacy.utf8))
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

    @Test("a staged payload this build cannot decode is refused, never written over")
    func unreadableStagedRowsAreRefusedNotOverwritten() throws {
        let (outbox, staged) = makeSuite()
        // Bytes under the outbox key that no `[PendingExtensionItem]` decode can
        // read. They are somebody's captures as far as anyone here knows.
        let stored = Data("[{\"id\":\"staged-by-a-future-build\",\"kind\":".utf8)
        staged.seed(stored)

        let outcome = outbox.commit(capture(text: "newer", attribution: .unattributed(.noPublishedIdentity)))

        // Refused, and said so — the alternative is claiming a save while
        // rewriting the rows that could not be read out of the way.
        #expect(outcome == .notCommitted(.stagedRowsUnreadable))
        #expect(staged.currentData == stored)
    }

    @Test("an undecodable payload is not reported as an empty outbox")
    func unreadableStagedRowsAreNotEmptiness() throws {
        let (outbox, staged) = makeSuite()
        staged.seed(Data("not json at all".utf8))
        guard case .unreadable = outbox.readStagedRows() else {
            Issue.record("undecodable bytes read back as rows")
            return
        }
        // An outbox that was never written IS empty, and says so differently.
        let (fresh, _) = makeSuite()
        guard case .rows(let rows) = fresh.readStagedRows() else {
            Issue.record("a never-written outbox read back as unreadable")
            return
        }
        #expect(rows.isEmpty)
    }

    @Test("the whole staged payload is bounded, not only the row count")
    func aggregatePayloadCeilingIsEnforced() {
        let outbox = ExtensionOutbox(storage: FakeOutboxStorage(.keeps))
        // Rows well inside the per-row ceiling, and far inside the row count.
        let filler = String(repeating: "x", count: 60 * 1024)
        var refusal: ExtensionCaptureCommit?
        for index in 0..<ExtensionCaptureLimits.maxStagedRows where refusal == nil {
            let outcome = outbox.commit(
                capture(text: "\(index)-\(filler)", attribution: .unattributed(.noPublishedIdentity))
            )
            if outcome != .committed { refusal = outcome }
        }

        // 200 x 64 KiB is 12.8 MB, and a commit holds it three times over. An
        // extension is killed long before that, and being killed here is being
        // killed mid-claim.
        #expect(refusal == .notCommitted(.outboxTooLarge))
        let staged = outbox.readAll()
        #expect(!staged.isEmpty)
        #expect(staged.count < ExtensionCaptureLimits.maxStagedRows)
        // Refused, not truncated: every row that IS staged is still whole.
        #expect(staged.allSatisfy { $0.text.hasSuffix(filler) })
    }

    @Test("a refused oversize payload leaves the rows already staged alone")
    func aggregateRefusalPreservesStagedRows() {
        let outbox = ExtensionOutbox(storage: FakeOutboxStorage(.keeps))
        let kept = capture(text: "a passage already saved", attribution: .unattributed(.noPublishedIdentity))
        #expect(outbox.commit(kept) == .committed)
        let huge = String(repeating: "y", count: ExtensionCaptureLimits.maxOutboxBytes)
        #expect(
            outbox.commit(capture(text: huge, attribution: .unattributed(.noPublishedIdentity)))
                == .notCommitted(.captureTooLarge)
        )
        #expect(outbox.readAll().map(\.id) == [kept.id])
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
        // The Action controller closes the extension after a save. It must do
        // so only on the callback the view makes after a confirmed commit —
        // never on its own. (It no longer opens the app: Action extensions
        // cannot, CR2-third-party-extensions-policy-05.)
        let controller = try AppGroupSurfaceGuardTests.source(
            at: "ActionExtension/ActionViewController.swift"
        )
        #expect(!controller.contains("commitToOutbox("))
        #expect(controller.contains("onStaged: { [weak self] in self?.finishAfterConfirmedSave() }"))
    }

    /// Attribution has to reach a real device, not just compile.
    ///
    /// The extensions are entitled to `group.com.chapterflow` and NOT to the
    /// app-private Keychain group the tokens live in (D2-AUTH-KEYCHAIN =
    /// NO_EXTENSION_TOKEN_SHARING). A Keychain read from an extension therefore
    /// cannot succeed for anybody — it returned "nobody is signed in" to every
    /// signed-in reader — and the fix is not to widen the Keychain but to read
    /// what the app publishes into the group both processes already share.
    @Test("the extension names the account from the App Group, not from the Keychain")
    func attributionComesFromThePublishedAppGroupIdentity() throws {
        let session = try AppGroupSurfaceGuardTests.source(
            at: "SharedExtensionKit/ExtensionTokenCheck.swift"
        )
        for keychainSymbol in [
            "kSecAttrAccessGroup", "SecItemCopyMatching", "kSecClassGenericPassword",
            "import Security",
        ] {
            #expect(!session.contains(keychainSymbol), "the extension still reads \(keychainSymbol)")
        }
        // Nor may it be re-entitled to one: the entitlement that made the dead
        // read look plausible is gone, and must stay gone.
        for entitlements in [
            "ShareExtension/ShareExtension.entitlements",
            "ActionExtension/ActionExtension.entitlements",
        ] {
            #expect(!(try AppGroupSurfaceGuardTests.source(at: entitlements))
                .contains("<key>keychain-access-groups</key>"))
        }

        // The key both trees spell, and the one the purge erases.
        #expect(session.contains("\"\(SharedCaptureIdentityStore.fingerprintKey)\""))
        let published = try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/SharedCaptureIdentity.swift"
        )
        #expect(published.contains("\"\(SharedCaptureIdentityStore.fingerprintKey)\""))

        // The subject is hashed by the app and never enters the extension, so
        // the hashing domain is no longer spelled twice — it is spelled once.
        #expect(!session.contains(AccountFingerprint.domain))
        #expect(!session.contains("import CryptoKit"))
        let owned = try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/ExtensionCapture.swift"
        )
        #expect(owned.contains("\"\(AccountFingerprint.domain)\""))

        // Every unattributed reason the extension can reach is a reason it can
        // state: absent, unreadable, and present-but-not-an-account.
        for reason in [
            UnattributedCaptureReason.noPublishedIdentity,
            .sessionUnreadable,
            .sessionWithoutSubject,
        ] {
            #expect(session.contains(".unattributed(.\(reason.rawValue))"))
        }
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
        "schemaVersion":2,"attribution":{"kind":"unattributed","reason":"noPublishedIdentity"}}]
        """
        let rows = try JSONDecoder().decode([PendingExtensionItem].self, from: Data(wire.utf8))
        #expect(rows.count == 2)
        #expect(rows[0].kind == .askQuery)
        #expect(rows[0].attribution == .account(fingerprint: fingerprintA))
        #expect(rows[1].attribution == .unattributed(.noPublishedIdentity))
    }
}
