import Foundation
import Testing
@testable import Persistence

/// WP-ID-01B (CL-007, CL-043): the App Group snapshot records which account
/// wrote it, and a reader shows it only to that account.
///
/// Every test reads a REAL, uniquely named `UserDefaults` suite. What these
/// cannot show is cross-process visibility — the widget is another process —
/// which is the W9 device pass's to evaluate.
@Suite("Shared state ownership")
@MainActor
struct SharedStateOwnershipTests {

    nonisolated static let accountA = "account-a"
    nonisolated static let accountB = "account-b"
    nonisolated static let fingerprintA = AccountFingerprint.of(accountSubject: accountA)
    nonisolated static let fingerprintB = AccountFingerprint.of(accountSubject: accountB)

    /// Every field differs from ``snapshotB``, so a mix of the two is visible.
    nonisolated static let snapshotA = SharedAppStateSnapshot(
        streakDays: 9, longestStreak: 20, streakShieldsHeld: 1, streakAtRisk: true,
        continueBookId: "book-a", continueBookTitle: "A-Book", continueBookCoverEmoji: "🅰️",
        continueBookCoverColor: "#AA0000", continueChapterNumber: 3, continueProgress: 0.25,
        dueReviewCount: 4, dailyGoalMinutes: 10, goalProgressMinutes: 3,
        lastUpdated: Date(timeIntervalSince1970: 1_800_000_000)
    )
    nonisolated static let snapshotB = SharedAppStateSnapshot(
        streakDays: 2, longestStreak: 5, streakShieldsHeld: 0, streakAtRisk: false,
        continueBookId: "book-b", continueBookTitle: "B-Book", continueBookCoverEmoji: "🅱️",
        continueBookCoverColor: "#0000BB", continueChapterNumber: 8, continueProgress: 0.75,
        dueReviewCount: 0, dailyGoalMinutes: 20, goalProgressMinutes: 7,
        lastUpdated: Date(timeIntervalSince1970: 1_800_086_400),
        unknownFields: [.dueReviewCount]
    )

    /// One test's App Group: its suite, the published identity, an owned writer.
    struct OwnershipGroup {
        let suiteName = "com.chapterflow.tests.ownership.\(UUID().uuidString)"
        var suite: UserDefaults { UserDefaults(suiteName: suiteName)! }
        var identity: SharedCaptureIdentityStore { SharedCaptureIdentityStore(suiteName: suiteName) }
        var reader: SharedStateReader { SharedStateReader(suiteName: suiteName) }

        func writer(debounce: TimeInterval = 0, artwork: WidgetArtworkStore? = nil,
                    cover: (any WidgetCoverProducing)? = nil) -> SharedStateWriter {
            SharedStateWriter(
                suiteName: suiteName, debounceInterval: debounce, artworkStore: artwork,
                coverProducer: cover, ownerBinding: .publishedCaptureIdentity
            )
        }

        func signIn(_ subject: String) { _ = identity.publish(accountSubject: subject) }
        func signOut() { _ = identity.clear() }
        func tearDown() { UserDefaults().removePersistentDomain(forName: suiteName) }
    }

    // MARK: - A. Torn write

    @Test("a torn flush never pairs a stamp with another owner's fields")
    func tornFlushNeverPairsANewStampWithAnotherOwnersFields() async throws {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        let recorder = WriteRecorder()
        let writer = try #require(Self.recordingWriter(suiteName: group.suiteName, recorder: recorder))
        group.signIn(Self.accountA)
        await writer.publishImmediately(Self.snapshotA)
        let stateA = WriteRecorder.state(of: group.suite)
        #expect(stateA[SharedStateKeys.ownerStamp] == Self.fingerprintA)

        group.signOut()
        group.signIn(Self.accountB)
        recorder.start()
        await writer.publishImmediately(Self.snapshotB)
        let states = recorder.recorded()
        let stateB = WriteRecorder.state(of: group.suite)
        #expect(stateB[SharedStateKeys.ownerStamp] == Self.fingerprintB)

        // Every individual write was seen, and there was a window with no stamp.
        #expect(states.count >= SharedStateKeys.all.count)
        #expect(states.contains { $0[SharedStateKeys.ownerStamp] == WriteRecorder.absent })
        func fields(_ state: [String: String]) -> [String: String] {
            state.filter { $0.key != SharedStateKeys.ownerStamp }
        }
        for (index, state) in states.enumerated() {
            switch state[SharedStateKeys.ownerStamp] {
            case Self.fingerprintA:
                #expect(fields(state) == fields(stateA), "write \(index): A's stamp over B's fields")
            case Self.fingerprintB:
                #expect(fields(state) == fields(stateB), "write \(index): B's stamp over A's fields")
            default:
                #expect(state[SharedStateKeys.ownerStamp] == WriteRecorder.absent)
            }
        }
    }

    /// An owned writer over a suite that records every write. Built outside
    /// the main actor so the suite is handed to the writer and never touched
    /// again: what the test reads is the recorder, and the suite by name.
    nonisolated static func recordingWriter(suiteName: String, recorder: WriteRecorder) -> SharedStateWriter? {
        guard let defaults = RecordingDefaults(suiteName: suiteName, recorder: recorder) else { return nil }
        return SharedStateWriter(
            defaults: defaults, ownerBinding: .publishedCaptureIdentity, debounceInterval: 0,
            artworkStore: nil, coverProducer: nil, widgetSurfaces: nil, reloadWindow: .seconds(60)
        )
    }

    // MARK: - E. Sign-out retains, and only the same account restores

    @Test("sign-out makes the snapshot unavailable, and the same account restores it")
    func signOutMakesTheSnapshotUnavailableAndTheSameAccountRestoresIt() async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        group.signIn(Self.accountA)
        await group.writer().publishImmediately(Self.snapshotA)
        #expect(group.reader.loadOwned()?.continueBookTitle == "A-Book")

        group.signOut()   // what `clearAccountPresentationState()` does
        #expect(group.reader.loadOwned() == nil)
        #expect(group.reader.ownership() == .unavailable(.noPublishedIdentity))
        // D-05: retained on disk, stamped, not deleted.
        #expect(group.suite.string(forKey: SharedStateKeys.ownerStamp) == Self.fingerprintA)
        #expect(group.reader.load().continueBookTitle == "A-Book")

        group.signIn(Self.accountB)
        #expect(group.reader.loadOwned() == nil)
        #expect(group.reader.ownership() == .unavailable(.anotherAccountsSnapshot))

        // A again, with no publish in between: displayable without a refetch.
        group.signOut()
        group.signIn(Self.accountA)
        let restored = group.reader.loadOwned()
        #expect(restored?.continueBookTitle == "A-Book")
        #expect(restored?.streakDays == 9)
        #expect(restored?.confirmedDueReviewCount == 4)
    }

    // MARK: - F. The outgoing account's pending work never lands

    // These three are `nonisolated`: off the main actor, which other suites
    // keep busy, so "sign-out while the write waits" is what actually happens.

    @Test("a publish enqueued before sign-out never lands")
    nonisolated func publishEnqueuedBeforeSignOutNeverLands() async throws {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        group.signIn(Self.accountA)
        let writer = group.writer(debounce: 2)
        await writer.publish(Self.snapshotA)
        group.signOut()   // while the publish waits on its debounce
        try await Task.sleep(for: .seconds(3))
        #expect(group.suite.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(group.suite.object(forKey: SharedStateKeys.ownerStamp) == nil)

        // The control: signed in throughout, the same publish lands.
        group.signIn(Self.accountA)
        await writer.publish(Self.snapshotA)
        for _ in 0..<500 where group.suite.object(forKey: SharedStateKeys.ownerStamp) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(group.reader.loadOwned()?.streakDays == 9)
    }

    @Test("writes queued in the flush chain before sign-out never land")
    nonisolated func writesQueuedInTheFlushChainBeforeSignOutNeverLand() async throws {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-own-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let artwork = WidgetArtworkStore(containerRoot: root)
        group.signIn(Self.accountA)
        let gate = GatedCoverProducer()
        let writer = group.writer(artwork: artwork, cover: gate)

        // The publish suspends inside its cover staging; the goal queues behind it.
        async let publish: Void = writer.publishImmediately(Self.snapshotA)
        for _ in 0..<500 where !gate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.hasEntered)
        async let goal: Void = writer.updateGoalState(goalMinutes: 30, progressMinutes: 5)
        try await Task.sleep(for: .milliseconds(200))
        group.signOut()
        gate.release()
        _ = await (publish, goal)

        for key in SharedStateKeys.all {
            #expect(group.suite.object(forKey: key) == nil, "\(key) landed after sign-out")
        }
        let staged = try #require(WidgetArtworkIdentity(bookId: "book-a", fingerprint: GatedCoverProducer.fingerprint))
        #expect(artwork.artwork(for: staged) == nil)
    }

    @Test("a publish queued before sign-out asks for no cover")
    nonisolated func publishQueuedBeforeSignOutAsksForNoCover() async throws {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-own-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        group.signIn(Self.accountA)
        let gate = GatedCoverProducer()
        let writer = group.writer(artwork: WidgetArtworkStore(containerRoot: root), cover: gate)

        // The first publish holds the chain inside its cover; the second queues behind it.
        async let first: Void = writer.publishImmediately(Self.snapshotA)
        for _ in 0..<500 where !gate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.hasEntered)
        async let second: Void = writer.publishImmediately(Self.snapshotA)
        try await Task.sleep(for: .milliseconds(200))
        let askedBeforeSignOut = gate.callCount
        group.signOut()
        gate.release()
        _ = await (first, second)
        // The queued publish is the outgoing account's: no cover is produced for it.
        #expect(gate.callCount == askedBeforeSignOut)
    }

    @Test("an account switch drops the outgoing account's debounced publish")
    nonisolated func accountSwitchDropsTheOutgoingAccountsPendingPublish() async throws {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        group.signIn(Self.accountA)
        let writer = group.writer(debounce: 2)
        await writer.publish(Self.snapshotA)
        group.signOut()
        group.signIn(Self.accountB)
        try await Task.sleep(for: .seconds(3))
        #expect(group.suite.object(forKey: SharedStateKeys.streakDays) == nil)

        // B's own first publish is stamped B, and shows only B's values.
        await writer.publishImmediately(Self.snapshotB)
        let owned = try #require(group.reader.loadOwned())
        #expect(owned.continueBookTitle == "B-Book")
        #expect(owned.confirmedDueReviewCount == nil)
        #expect(group.suite.string(forKey: SharedStateKeys.ownerStamp) == Self.fingerprintB)
    }

    // MARK: - G. A goal-only write refuses another account's stamp

    @Test("a goal-only update never lands under another account's stamp")
    func goalOnlyUpdateNeverLandsUnderAnotherAccountsStamp() async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        group.signIn(Self.accountA)
        await group.writer().publishImmediately(Self.snapshotA)

        group.signOut()
        group.signIn(Self.accountB)
        // B, before B's first owned flush — on the writer that published A's,
        // and on a fresh launch's.
        await group.writer().updateGoalState(goalMinutes: 30, progressMinutes: 9)
        #expect(group.suite.object(forKey: SharedStateKeys.dailyGoalMinutes) as? Int == 10)
        #expect(group.suite.object(forKey: SharedStateKeys.goalProgressMinutes) as? Int == 3)
        #expect(group.suite.string(forKey: SharedStateKeys.ownerStamp) == Self.fingerprintA)

        // The control: A's own goal change lands under A's stamp, which it keeps.
        group.signOut()
        group.signIn(Self.accountA)
        await group.writer().updateGoalState(goalMinutes: 20, progressMinutes: 6)
        #expect(group.reader.loadOwned()?.dailyGoalMinutes == 20)
        #expect(group.reader.loadOwned()?.confirmedGoalProgressMinutes == 6)
        #expect(group.suite.string(forKey: SharedStateKeys.ownerStamp) == Self.fingerprintA)
    }

    @Test("a goal-only update never lands over an unstamped snapshot")
    func goalOnlyUpdateNeverLandsOverALegacySnapshot() async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        await SharedStateWriter(suiteName: group.suiteName, debounceInterval: 0).publishImmediately(Self.snapshotA)
        #expect(group.suite.object(forKey: SharedStateKeys.ownerStamp) == nil)
        group.signIn(Self.accountB)

        await group.writer().updateGoalState(goalMinutes: 30, progressMinutes: 9)

        #expect(group.suite.object(forKey: SharedStateKeys.dailyGoalMinutes) as? Int == 10)
        #expect(group.suite.object(forKey: SharedStateKeys.ownerStamp) == nil)
    }

    // MARK: - I. Owned readers; legacy; malformed; unknown

    @Test("the owned load refuses another account's card")
    func ownedLoadRefusesAnotherAccountsCard() async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        group.signIn(Self.accountA)
        await group.writer().publishImmediately(Self.snapshotA)
        group.signOut()
        group.signIn(Self.accountB)

        #expect(group.reader.load().continueBookTitle == "A-Book")   // it is there
        #expect(group.reader.loadOwned() == nil)                     // and it is not B's
    }

    @Test("an unstamped legacy snapshot is never attributed, and the first owned flush replaces it")
    func unstampedLegacySnapshotIsNeverAttributed() async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        await SharedStateWriter(suiteName: group.suiteName, debounceInterval: 0).publishImmediately(Self.snapshotA)
        group.signIn(Self.accountB)
        #expect(group.reader.ownership() == .unavailable(.noOwnerStamp))
        #expect(group.reader.loadOwned() == nil)

        var known = Self.snapshotB
        known.unknownFields = [.continueReading]
        await group.writer().publishImmediately(known)
        let owned = group.reader.loadOwned()
        #expect(owned?.streakDays == 2)
        #expect(owned?.continueBookId == nil)   // nothing of the legacy card survives
        #expect(group.suite.object(forKey: SharedStateKeys.continueBookTitle) == nil)
    }

    enum Stored: Sendable, CustomTestStringConvertible {
        case absent, text(String), number(Int)
        var testDescription: String { "\(self)" }
        func write(_ key: String, to suite: UserDefaults) {
            switch self {
            case .absent: suite.removeObject(forKey: key)
            case .text(let value): suite.set(value, forKey: key)
            case .number(let value): suite.set(value, forKey: key)
            }
        }
    }

    struct MalformedCase: Sendable, CustomTestStringConvertible {
        let stamp: Stored
        let identity: Stored
        let reason: SharedSnapshotUnavailability
        var testDescription: String { "stamp \(stamp), identity \(identity)" }
        init(_ stamp: Stored, _ identity: Stored, _ reason: SharedSnapshotUnavailability) {
            (self.stamp, self.identity, self.reason) = (stamp, identity, reason)
        }
    }

    nonisolated static let malformed: [MalformedCase] = [
        MalformedCase(.absent, .text(fingerprintA), .noOwnerStamp),
        MalformedCase(.text(fingerprintA.uppercased()), .text(fingerprintA), .malformedOwnerStamp),
        MalformedCase(.text(String(fingerprintA.dropLast())), .text(fingerprintA), .malformedOwnerStamp),
        MalformedCase(.text(String(repeating: "٣", count: 64)), .text(fingerprintA), .malformedOwnerStamp),
        MalformedCase(.number(42), .text(fingerprintA), .malformedOwnerStamp),
        MalformedCase(.text(fingerprintA), .absent, .noPublishedIdentity),
        MalformedCase(.text(fingerprintA), .text("account-a"), .malformedPublishedIdentity),
        MalformedCase(.text(fingerprintA), .number(7), .malformedPublishedIdentity),
        MalformedCase(.text(fingerprintA), .text(fingerprintB), .anotherAccountsSnapshot),
    ]

    @Test("absent, malformed and mismatched values are unavailable", arguments: malformed)
    func malformedValuesAreUnavailable(_ value: MalformedCase) async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        group.signIn(Self.accountA)
        await group.writer().publishImmediately(Self.snapshotA)
        value.stamp.write(SharedStateKeys.ownerStamp, to: group.suite)
        value.identity.write(SharedCaptureIdentityStore.fingerprintKey, to: group.suite)

        #expect(group.reader.ownership() == .unavailable(value.reason))
        #expect(group.reader.loadOwned() == nil)
    }

    @Test("an unreadable suite is unavailable, never empty")
    func unreadableSuiteIsUnavailable() {
        #expect(SharedSnapshotOwnership.evaluate(in: nil) == .unavailable(.suiteUnreadable))
    }

    @Test("unknown counts come back unknown, never zero")
    func ownedLoadReportsUnknownCountsAsUnknown() async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        group.signIn(Self.accountA)
        var unknown = Self.snapshotA
        unknown.unknownFields = [.dueReviewCount, .goalProgressMinutes]
        await group.writer().publishImmediately(unknown)
        var owned = group.reader.loadOwned()
        #expect(owned?.confirmedDueReviewCount == nil)
        #expect(owned?.confirmedGoalProgressMinutes == nil)

        // A marker this build cannot read is not "nothing unknown".
        group.suite.set("garbage", forKey: SharedStateKeys.unknownFields)
        owned = group.reader.loadOwned()
        #expect(owned?.unknownFields == Set(SharedAppStateUnknownField.allCases))

        // And an absent count with no marker carries no number either.
        group.suite.removeObject(forKey: SharedStateKeys.unknownFields)
        group.suite.removeObject(forKey: SharedStateKeys.dueReviewCount)
        #expect(group.reader.loadOwned()?.confirmedDueReviewCount == nil)
        #expect(SharedAppStateUnknownField.allCases.map(\.rawValue).sorted()
            == ["continueReading", "dueReviewCount", "goalProgressMinutes"])
    }

    @Test("a background publish nobody is signed in for is refused, and requests no reload")
    func aRefusedPublishRequestsNoReload() async {
        let group = OwnershipGroup()
        defer { group.tearDown() }
        let spy = WidgetRefreshSpy()
        let writer = SharedStateWriter(
            suiteName: group.suiteName, debounceInterval: 0, ownerBinding: .publishedCaptureIdentity,
            widgetSurfaces: spy
        )
        await writer.publishImmediately(Self.snapshotA)
        #expect(group.suite.object(forKey: SharedStateKeys.streakDays) == nil)
        #expect(spy.reloadCount == 0)
    }

    // MARK: - The shipped writer's owner

    /// `SharedStateWriter.shared` is built with no arguments, so the default
    /// binding IS production's: an unowned default commits no stamp, and every
    /// widget and Live Activity would show "unavailable" for every account.
    /// Read by reflection, because the only way to watch the default act is to
    /// write the real App Group suite, which a host test must not touch.
    @Test("the shipped writer binds to the published identity, and a test suite's to nobody")
    func shippedWriterBindsToThePublishedIdentity() throws {
        func isPublished(_ writer: SharedStateWriter) throws -> Bool {
            let child = Mirror(reflecting: writer).children.first { $0.label == "ownerBinding" }
            let binding = try #require(child?.value as? SharedStateOwnerBinding)
            if case .publishedCaptureIdentity = binding { return true }
            return false
        }
        #expect(try isPublished(.shared))
        #expect(try isPublished(SharedStateWriter()))
        #expect(try !isPublished(SharedStateWriter(suiteName: "com.chapterflow.tests.unbound")))
        #expect(try isPublished(SharedStateWriter(suiteName: "com.chapterflow.tests.unbound",
                                                  ownerBinding: .publishedCaptureIdentity)))
        #expect(try !isPublished(SharedStateWriter(ownerBinding: .unowned)))
    }

    // MARK: - The order the app publishes the identity in

    /// A goal change cannot fall between scope activation and the identity
    /// being published: the feature models (whose goal changes reach the
    /// writer) are installed, and the identity published, in one main-actor
    /// run with no suspension between them. And every path out clears it.
    @Test("the identity is published in the same main-actor step that installs the models")
    func identityIsPublishedBeforeAGoalChangeCanRun() throws {
        let text = try AppGroupSurfaceGuardTests.source(
            at: "Packages/AppFeature/Sources/AppFeature/SessionCoordinator.swift"
        )
        let activated = try #require(text.range(of: "await scope.activate()"))
        let installed = try #require(text.range(of: "installSessionFeatureModels(for: scope)"))
        let published = try #require(text.range(of: "captureIdentity.publish(accountSubject: context.accountID)"))
        #expect(activated.upperBound < installed.lowerBound)
        #expect(installed.upperBound < published.lowerBound)
        #expect(!text[installed.upperBound..<published.lowerBound].contains("await"))
        let clear = try #require(text.components(separatedBy: "private func clearAccountPresentationState(")
            .dropFirst().first?.components(separatedBy: "\n    }").first)
        #expect(clear.contains("captureIdentity.clear()"))
    }
}

// MARK: - AppGroupSurfaceGuardTests: the owner rule's spellings and readers

extension AppGroupSurfaceGuardTests {

    static let ownerRule = "SharedExtensionKit/WidgetSnapshotOwnership.swift"

    @Test("the widget and Persistence spell the owner rule's keys the same")
    func widgetAndPersistenceSpellTheOwnerRuleKeysTheSame() throws {
        let rule = try Self.source(at: Self.ownerRule)
        #expect(rule.contains("static let ownerStampKey = \"\(SharedStateKeys.ownerStamp)\""))
        #expect(rule.contains("static let publishedIdentityKey = \"\(SharedCaptureIdentityStore.fingerprintKey)\""))
        #expect(rule.contains("static let unknownFieldsKey = \"\(SharedStateKeys.unknownFields)\""))
        for field in SharedAppStateUnknownField.allCases {
            #expect(rule.contains("case \(field.rawValue)\n"), "the widget does not know \(field)")
        }
        // Both sides accept exactly 64 lowercase ASCII hex digits.
        let shape = "value.utf8.count == 64"
        let digits = "(0x30...0x39).contains($0) || (0x61...0x66).contains($0)"
        let persistence = try Self.source(at: "Packages/Persistence/Sources/Persistence/SharedStateReader.swift")
        for text in [rule, persistence] { #expect(text.contains(shape) && text.contains(digits)) }

        // Every `shared.*` literal the widget target spells, across its reader and
        // the rule, is a key the writer declares — and every key the writer
        // declares is spelled there.
        let widget = try Self.source(at: "ChapterflowWidgets/WidgetDataReader.swift") + rule
        let pattern = try NSRegularExpression(pattern: "\"shared\\.[A-Za-z]+\"")
        let spelled = Set(pattern.matches(in: widget, range: NSRange(widget.startIndex..., in: widget))
            .compactMap { Range($0.range, in: widget).map { widget[$0].trimmingCharacters(in: ["\""]) } })
        #expect(spelled == Set(SharedStateKeys.all))
    }

    @Test("nothing outside Persistence reads the snapshot without the owner rule")
    func noProductionReaderSkipsTheOwnerRule() throws {
        let readers = try Self.filesContaining(["SharedStateReader("], compacted: true)
            .filter { !$0.hasPrefix("Packages/Persistence/Sources/") }
        #expect(readers.contains("ChapterFlow/LiveActivities/LiveActivityInstaller.swift"))
        for path in readers {
            let text = try Self.source(at: path)
            #expect(!Self.containsAny(text, of: [".load()"]), "\(path) reads the snapshot with no owner check")
        }
        let installer = try Self.source(at: "ChapterFlow/LiveActivities/LiveActivityInstaller.swift")
        #expect(installer.components(separatedBy: "SharedStateReader().loadOwned()").count == 3)
        // The widget reads the suite in one place: the owned card read.
        let suiteReaders = try Self.filesContaining(["UserDefaults(suiteName: appGroupID)"])
        #expect(suiteReaders == ["ChapterflowWidgets/WidgetDataReader.swift"])
    }

    @Test("the widget's owner rule ships in the widget target and nowhere else")
    func ownerRuleShipsInTheWidgetTarget() throws {
        let manifest = try Self.source(at: "SharedExtensionKit/Package.swift")
        #expect(manifest.contains("\"WidgetSnapshotOwnership.swift\""))
        let project = try Self.source(at: "ChapterFlow.xcodeproj/project.pbxproj")
        #expect(project.components(separatedBy: "WidgetSnapshotOwnership.swift in Sources */,").count == 2)
        #expect(project.contains("path = WidgetSnapshotOwnership.swift"))
    }
}

// MARK: - Test doubles

/// The snapshot keys as they stood after every individual write.
final class WriteRecorder: @unchecked Sendable {
    static let absent = "∅"
    private let lock = NSLock()
    private var recording = false
    private var states: [[String: String]] = []

    func start() { lock.withLock { recording = true; states = [] } }
    func recorded() -> [[String: String]] { lock.withLock { states } }

    static func state(of defaults: UserDefaults) -> [String: String] {
        Dictionary(uniqueKeysWithValues: SharedStateKeys.all.map { key in
            (key, defaults.object(forKey: key).map { String(describing: $0) } ?? absent)
        })
    }

    func capture(_ defaults: UserDefaults) {
        let state = Self.state(of: defaults)
        lock.withLock { if recording { states.append(state) } }
    }
}

/// A suite that hands its recorder the snapshot keys after every write.
final class RecordingDefaults: UserDefaults {
    private let recorder: WriteRecorder

    init?(suiteName: String, recorder: WriteRecorder) {
        self.recorder = recorder
        super.init(suiteName: suiteName)
    }

    override func set(_ value: Any?, forKey defaultName: String) { super.set(value, forKey: defaultName); recorder.capture(self) }
    override func set(_ value: Int, forKey defaultName: String) { super.set(value, forKey: defaultName); recorder.capture(self) }
    override func set(_ value: Bool, forKey defaultName: String) { super.set(value, forKey: defaultName); recorder.capture(self) }
    override func set(_ value: Double, forKey defaultName: String) { super.set(value, forKey: defaultName); recorder.capture(self) }
    override func set(_ value: Float, forKey defaultName: String) { super.set(value, forKey: defaultName); recorder.capture(self) }
    override func removeObject(forKey defaultName: String) { super.removeObject(forKey: defaultName); recorder.capture(self) }
}

/// A cover producer that holds a flush inside its staging `await` until the
/// test releases it (or the writer's own artwork deadline gives up on it).
final class GatedCoverProducer: WidgetCoverProducing, @unchecked Sendable {
    static let fingerprint = "gated-cover-v1"
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var calls = 0

    var hasEntered: Bool { lock.withLock { entered } }
    var callCount: Int { lock.withLock { calls } }
    func release() { lock.withLock { released = true } }

    func stagedCover(for bookId: String, byteBudget: Int) async -> StagedWidgetCover? {
        lock.withLock { entered = true; calls += 1 }
        while !lock.withLock({ released }) {
            guard !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return StagedWidgetCover(fingerprint: Self.fingerprint, data: Data(repeating: 0x5A, count: 256))
    }
}
