import Foundation
import Persistence
import Testing
@testable import AppFeature

/// WP-ACCOUNT-02 round 3 — the App Group content this package owns, and the
/// erasure that lives one package below it.
///
/// `Persistence` cannot import `AppFeature`, so ``AppGroupAccountKeys`` spells
/// the App-Intent keys out as literals. This suite is what stops the two
/// copies drifting: it sees both, and it fails when `IntentKeys` gains a key
/// the purge would not remove — a key that would leave a deleted account's
/// reading minutes or playback state in the group the widgets share.
@Suite("App Group erasure contract")
struct AppGroupErasureContractTests {

    @Test("every App-Intent key the app writes is a key the erasure removes")
    func intentKeysAreErased() {
        let declared = [
            IntentKeys.pendingReadingMinutes,
            IntentKeys.audioControlCommand,
            IntentKeys.controlPendingAction,
            IntentKeys.isAudioPlaying,
        ]
        #expect(Set(declared) == Set(AppGroupAccountKeys.intentArtifacts))
        #expect(Set(AppGroupAccountKeys.extensionStaging).isSuperset(of: Set(declared)))
    }

    /// The list above is written by hand, so it can go stale exactly the way
    /// the Persistence copy can. This reads `IntentKeys` itself: a fifth key
    /// declared there fails here until it is erased too.
    @Test("IntentKeys declares no key beyond the four the erasure knows")
    func intentKeysSourceDeclaresNothingElse() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AppFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // AppFeature (package)
            .appending(path: "Sources/AppFeature/Intents/IntentKeys.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: "static let [A-Za-z]+ = \"([^\"]+)\"")
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let values = pattern.matches(in: text, range: range).compactMap { match -> String? in
            guard let found = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[found])
        }

        #expect(values.count == 4)
        #expect(Set(values) == Set(AppGroupAccountKeys.intentArtifacts))
    }

    /// The Focus key is the one App Group value this package writes that an
    /// erasure deliberately leaves: it describes the device's Focus, not the
    /// account. It is named in ``AccountErasureExclusion/deviceLevelSettings``,
    /// and it must not quietly become account content the purge misses.
    @Test("the Focus filter key is not erasable account content")
    func focusFilterKeyIsExcludedNotForgotten() {
        #expect(!AppGroupAccountKeys.extensionStaging.contains(
            FocusFilterKeys.isReadingFocusActive
        ))
        #expect(!SharedStateKeys.all.contains(FocusFilterKeys.isReadingFocusActive))
        #expect(AccountErasureExclusion.allCases.contains(.deviceLevelSettings))
    }

    // MARK: - Composition

    @Test("the composition root erases the real App Group, and unseals for the next account")
    func compositionRootWiresTheAppGroupPurge() throws {
        let composition = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/AppFeature/SessionFeatureModels.swift")
        let source = try String(contentsOf: composition, encoding: .utf8)
        let code = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
            .joined(separator: "\n")

        // Assembled at runtime so this guard cannot match its own explanation.
        let productionPurge = "appGroup: ." + "production()"
        let unseal = "SharedStateWriter.shared.resume" + "Publishing()"
        // A hermetic App Group here would erase a test suite instead of the
        // group the widgets and extensions actually share.
        #expect(code.contains(productionPurge))
        // A new account's session lifts the seal the deleted account's purge
        // put on the publisher; without this the next account's widgets would
        // stay empty for the life of the process.
        #expect(code.contains(unseal))
    }

    /// WP-COVER-02 — the staged-cover slot has a writer attached in production.
    ///
    /// `SharedStateWriter.configure(snapshotContainer:)` shows what happens
    /// when it does not: that seam exists, is tested, and no shipping code path
    /// calls it, so the SwiftData half of the App Group snapshot has never been
    /// written by the app. The artwork slot must not join it. This reads the
    /// composition root and fails if the attachment goes.
    @Test("the staged-cover slot is attached at app startup")
    func artworkStoreIsWiredAtStartup() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AppFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // AppFeature (package)
            .appending(path: "Sources/AppFeature/AppModel.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        #expect(text.contains("SharedStateWriter.shared.configure(artworkStore: .production())"))

        // And it is attached where process-long services are, not inside a
        // session: the slot has to be pruned by every publish, including the
        // ones a signed-out process makes.
        let activate = try #require(
            text.components(separatedBy: "func activateRequiredServices() {")
                .dropFirst().first
        )
        let body = try #require(activate.components(separatedBy: "\n    }").first)
        #expect(body.contains("configure(artworkStore: .production())"))

        // And BEFORE the owed purge, which erases THROUGH that publisher. Two
        // unstructured tasks have no order between them: a purge that ran first
        // would reach `eraseSharedState()` with no slot attached, where the
        // artwork half of the answer is vacuously true. Persistence's
        // `artworkIsRemovedEvenWhenThePublisherHasNoSlot` proves the purge
        // clears the directory anyway; this stops the app depending on that.
        let attached = try #require(body.range(of: "configure(artworkStore: .production())"))
        let settled = try #require(body.range(of: "settleOwedPurge()"))
        #expect(
            attached.upperBound < settled.lowerBound,
            "the staged-cover slot is attached after the purge that erases through it"
        )
    }
}
