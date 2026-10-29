import Testing
import Foundation
@testable import LibraryFeature
import Models
import Persistence

// MARK: - Helpers

@MainActor
private func makeStore(_ name: String) -> KeyValueStore {
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return KeyValueStore(defaults: defaults)
}

@MainActor
private func makePrefs(_ name: String, tone: ReadingTone = .direct, depth: DepthVariant = .medium) -> AppPreferences {
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    let prefs = AppPreferences(defaults: defaults)
    prefs.readingTone = tone
    prefs.depthVariant = depth
    return prefs
}

// MARK: - BookPreferencesModel tests

@Suite("BookPreferencesModel")
@MainActor
struct BookPreferencesModelTests {

    // MARK: - Initial state from global prefs (no override)

    @Test("defaults to global depthVariant when no per-book override")
    func defaultsToGlobalDepth() {
        let prefs = makePrefs("bpm.nooverride.depth", depth: .hard)
        let model = BookPreferencesModel(
            bookId: "book-1",
            variantFamily: .emh,
            store: makeStore("bpm.nooverride.depth.store"),
            preferences: prefs
        )
        #expect(model.selectedVariant == .hard)
        #expect(!model.hasPerBookOverride)
    }

    @Test("defaults to global readingTone when no per-book override")
    func defaultsToGlobalTone() {
        let prefs = makePrefs("bpm.nooverride.tone", tone: .gentle)
        let model = BookPreferencesModel(
            bookId: "book-2",
            variantFamily: .emh,
            store: makeStore("bpm.nooverride.tone.store"),
            preferences: prefs
        )
        #expect(model.selectedTone == .gentle)
        #expect(!model.hasPerBookOverride)
    }

    // MARK: - Restores from per-book override

    @Test("restores saved per-book variant from store")
    func restoresSavedVariant() throws {
        let store = makeStore("bpm.restore.variant")
        let saved = BookReadingPreferences(variantKeyRaw: "easy", toneKeyRaw: "gentle")
        try store.set(saved, forKey: BookReadingPreferences.storageKey(for: "book-5"))
        let model = BookPreferencesModel(
            bookId: "book-5",
            variantFamily: .emh,
            store: store,
            preferences: makePrefs("bpm.restore.variant.prefs")
        )
        #expect(model.selectedVariant == .easy)
        #expect(model.hasPerBookOverride)
    }

    @Test("restores saved per-book tone from store")
    func restoresSavedTone() throws {
        let store = makeStore("bpm.restore.tone")
        let saved = BookReadingPreferences(variantKeyRaw: "medium", toneKeyRaw: "competitive")
        try store.set(saved, forKey: BookReadingPreferences.storageKey(for: "book-6"))
        let model = BookPreferencesModel(
            bookId: "book-6",
            variantFamily: .emh,
            store: store,
            preferences: makePrefs("bpm.restore.tone.prefs")
        )
        #expect(model.selectedTone == .competitive)
    }

    // MARK: - Local persistence on change

    @Test("changing selectedVariant immediately writes to store and sets hasPerBookOverride")
    func variantChangePersists() throws {
        let store = makeStore("bpm.persist.variant")
        let model = BookPreferencesModel(
            bookId: "book-9",
            variantFamily: .emh,
            store: store,
            preferences: makePrefs("bpm.persist.variant.prefs")
        )
        model.selectedVariant = .hard
        let saved = store.value(BookReadingPreferences.self, forKey: BookReadingPreferences.storageKey(for: "book-9"))
        #expect(saved?.variantKeyRaw == "hard")
        #expect(model.hasPerBookOverride)
    }

    @Test("changing selectedTone immediately writes to store")
    func toneChangePersists() throws {
        let store = makeStore("bpm.persist.tone")
        let model = BookPreferencesModel(
            bookId: "book-10",
            variantFamily: .emh,
            store: store,
            preferences: makePrefs("bpm.persist.tone.prefs")
        )
        model.selectedTone = .gentle
        let saved = store.value(BookReadingPreferences.self, forKey: BookReadingPreferences.storageKey(for: "book-10"))
        #expect(saved?.toneKeyRaw == "gentle")
    }

    /// Invariant 28: the sheet owns depth and tone only, so a change keeps the
    /// learning mode and audio default an earlier build stored for this book.
    @Test("a depth or tone change in the sheet keeps the stored learning mode and audio default")
    func sheetDepthChangeKeepsStoredLearningModeAndAudio() throws {
        let store = makeStore("bpm.persist.keeps")
        let key = BookReadingPreferences.storageKey(for: "book-keeps")
        try store.set(
            BookReadingPreferences(
                variantKeyRaw: "medium", toneKeyRaw: "direct", learningMode: "listening", audioNarrationEnabled: true
            ),
            forKey: key
        )
        let model = BookPreferencesModel(
            bookId: "book-keeps",
            variantFamily: .emh,
            store: store,
            preferences: makePrefs("bpm.persist.keeps.prefs")
        )
        model.selectedVariant = .hard
        model.selectedTone = .gentle
        let saved = try #require(store.value(BookReadingPreferences.self, forKey: key))
        #expect(saved.variantKeyRaw == "hard")
        #expect(saved.toneKeyRaw == "gentle")
        #expect(saved.learningMode == "listening", "a sheet save reset the stored learning mode")
        #expect(saved.audioNarrationEnabled, "a sheet save reset the stored audio default")
    }

    // MARK: - Reset to global defaults

    @Test("resetToGlobalDefaults clears per-book store and hasPerBookOverride")
    func resetClearsOverride() throws {
        let store = makeStore("bpm.reset")
        let prefs = makePrefs("bpm.reset.prefs", tone: .gentle, depth: .easy)
        // Pre-set an override
        let saved = BookReadingPreferences(variantKeyRaw: "hard", toneKeyRaw: "competitive")
        try store.set(saved, forKey: BookReadingPreferences.storageKey(for: "book-reset"))
        let model = BookPreferencesModel(
            bookId: "book-reset",
            variantFamily: .emh,
            store: store,
            preferences: prefs
        )
        #expect(model.hasPerBookOverride)
        model.resetToGlobalDefaults()
        #expect(!model.hasPerBookOverride)
        let afterReset = store.value(BookReadingPreferences.self, forKey: BookReadingPreferences.storageKey(for: "book-reset"))
        #expect(afterReset == nil)
    }

    @Test("resetToGlobalDefaults restores global variant")
    func resetRestoresGlobalVariant() throws {
        let store = makeStore("bpm.reset.variant")
        let prefs = makePrefs("bpm.reset.variant.prefs", depth: .easy)
        let saved = BookReadingPreferences(variantKeyRaw: "hard", toneKeyRaw: "competitive")
        try store.set(saved, forKey: BookReadingPreferences.storageKey(for: "book-reset2"))
        let model = BookPreferencesModel(
            bookId: "book-reset2",
            variantFamily: .emh,
            store: store,
            preferences: prefs
        )
        model.resetToGlobalDefaults()
        #expect(model.selectedVariant == .easy)
    }

    @Test("resetToGlobalDefaults restores global tone")
    func resetRestoresGlobalTone() throws {
        let store = makeStore("bpm.reset.tone")
        let prefs = makePrefs("bpm.reset.tone.prefs", tone: .gentle)
        let saved = BookReadingPreferences(variantKeyRaw: "hard", toneKeyRaw: "competitive")
        try store.set(saved, forKey: BookReadingPreferences.storageKey(for: "book-reset3"))
        let model = BookPreferencesModel(
            bookId: "book-reset3",
            variantFamily: .emh,
            store: store,
            preferences: prefs
        )
        model.resetToGlobalDefaults()
        #expect(model.selectedTone == .gentle)
    }

    // MARK: - availableVariants

    @Test("availableVariants returns EMH keys for .emh family")
    func availableVariantsEMH() {
        let model = BookPreferencesModel(
            bookId: "book-av-emh",
            variantFamily: .emh,
            store: makeStore("bpm.av.emh"),
            preferences: makePrefs("bpm.av.emh.prefs")
        )
        #expect(model.availableVariants == [.easy, .medium, .hard])
    }

    @Test("availableVariants returns PBC keys for .pbc family")
    func availableVariantsPBC() {
        let model = BookPreferencesModel(
            bookId: "book-av-pbc",
            variantFamily: .pbc,
            store: makeStore("bpm.av.pbc"),
            preferences: makePrefs("bpm.av.pbc.prefs")
        )
        #expect(model.availableVariants == [.precise, .balanced, .challenging])
    }

    @Test("availableVariants returns empty for unknown family")
    func availableVariantsUnknown() {
        let model = BookPreferencesModel(
            bookId: "book-av-unknown",
            variantFamily: .unknown("future"),
            store: makeStore("bpm.av.unknown"),
            preferences: makePrefs("bpm.av.unknown.prefs")
        )
        #expect(model.availableVariants.isEmpty)
    }

    // MARK: - Display helpers

    @Test("displayName returns correct string for each VariantKey")
    func displayNamesVariants() {
        let model = BookPreferencesModel(
            bookId: "book-dn",
            variantFamily: .emh,
            store: makeStore("bpm.dn.store"),
            preferences: makePrefs("bpm.dn.prefs")
        )
        #expect(model.displayName(for: .easy) == "Easy")
        #expect(model.displayName(for: .medium) == "Medium")
        #expect(model.displayName(for: .hard) == "Hard")
        #expect(model.displayName(for: .precise) == "Precise")
        #expect(model.displayName(for: .balanced) == "Balanced")
        #expect(model.displayName(for: .challenging) == "Challenging")
        #expect(model.displayName(for: VariantKey.unknown("x")) == "")
    }

    @Test("displayName returns correct string for each ToneKey")
    func displayNamesTones() {
        let model = BookPreferencesModel(
            bookId: "book-dn-tone",
            variantFamily: .emh,
            store: makeStore("bpm.dn.tone.store"),
            preferences: makePrefs("bpm.dn.tone.prefs")
        )
        #expect(model.displayName(for: .gentle) == "Gentle")
        #expect(model.displayName(for: .direct) == "Direct")
        #expect(model.displayName(for: .competitive) == "Competitive")
        #expect(model.displayName(for: ToneKey.unknown("x")) == "")
    }
}

// MARK: - BookReadingPreferences extended Codable tests

@Suite("BookReadingPreferences extended Codable")
struct BookReadingPreferencesExtendedTests {

    @Test("v1 stored JSON (without learningMode/audioNarrationEnabled) decodes with defaults")
    func v1JSONDecodesWithDefaults() throws {
        let v1Json = """
        {"variantKeyRaw":"hard","toneKeyRaw":"competitive"}
        """
        let decoded = try JSONDecoder().decode(BookReadingPreferences.self, from: Data(v1Json.utf8))
        #expect(decoded.variantKeyRaw == "hard")
        #expect(decoded.toneKeyRaw == "competitive")
        #expect(decoded.learningMode == "reading")
        #expect(!decoded.audioNarrationEnabled)
    }

    @Test("full v2 stored JSON round-trips correctly")
    func v2JSONRoundTrip() throws {
        let prefs = BookReadingPreferences(
            variantKeyRaw: "balanced",
            toneKeyRaw: "gentle",
            learningMode: "listening",
            audioNarrationEnabled: true
        )
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(BookReadingPreferences.self, from: data)
        #expect(decoded.variantKeyRaw == "balanced")
        #expect(decoded.toneKeyRaw == "gentle")
        #expect(decoded.learningMode == "listening")
        #expect(decoded.audioNarrationEnabled)
    }
}

// MARK: - LearningMode tests

@Suite("LearningMode")
struct LearningModeTests {

    @Test("all cases have stable rawValues")
    func stableRawValues() {
        #expect(LearningMode.reading.rawValue == "reading")
        #expect(LearningMode.listening.rawValue == "listening")
        #expect(LearningMode.reviewing.rawValue == "reviewing")
    }

    @Test("displayName returns non-empty string for each case")
    func displayNames() {
        for mode in LearningMode.allCases {
            #expect(!mode.displayName.isEmpty)
        }
    }

    @Test("systemImage returns non-empty string for each case")
    func systemImages() {
        for mode in LearningMode.allCases {
            #expect(!mode.systemImage.isEmpty)
        }
    }

    @Test("Codable round-trip preserves all cases")
    func codableRoundTrip() throws {
        for mode in LearningMode.allCases {
            let data = try JSONEncoder().encode(mode)
            let decoded = try JSONDecoder().decode(LearningMode.self, from: data)
            #expect(decoded == mode)
        }
    }
}

// MARK: - Per-book honesty (CL-053, CL-113, OD-10)

/// Source guards for what the per-book sheet promises and where its choices go.
/// They read the sources because the defects are promises and paths, not values.
@Suite("Per-book preferences honesty")
struct PerBookPreferencesHonestyTests {

    /// `Packages/LibraryFeature`, from this file's path.
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func librarySource(_ relative: String) throws -> String {
        try String(
            contentsOf: packageRoot.appending(path: "Sources/LibraryFeature/\(relative)"),
            encoding: .utf8
        )
    }

    /// Every `.swift` file under `Packages/*/Sources`, keyed by its path below `Packages/`.
    static func packageSources() -> [(path: String, source: String)] {
        let packages = packageRoot.deletingLastPathComponent()
        let dirs = (try? FileManager.default.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)) ?? []
        var files: [(path: String, source: String)] = []
        for dir in dirs {
            guard let walker = FileManager.default.enumerator(
                at: dir.appending(path: "Sources"), includingPropertiesForKeys: nil
            ) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                guard !url.path.contains("/.build/"), let source = try? String(contentsOf: url, encoding: .utf8) else {
                    continue
                }
                files.append((String(url.path.dropFirst(packages.path.count + 1)), source))
            }
        }
        return files
    }

    /// CL-053, invariant 27: "Start with Audio" and "Learning Mode" promised
    /// reader behaviour nothing performs, so neither control nor its copy remains.
    @Test("the per-book sheet promises nothing the reader ignores")
    func bookPreferencesSheetPromisesNothingTheReaderIgnores() throws {
        let sheet = try Self.librarySource("Views/BookPreferencesSheet.swift")
        let model = try Self.librarySource("Model/BookPreferencesModel.swift")
        #expect(sheet.contains("depthSection") && sheet.contains("toneSection"), "read the wrong sheet")
        for needle in [
            "Start with Audio", "Learning Mode", "opens automatically", "default entry point",
            "learningModeSection", "audioSection", "model.learningMode", "model.audioNarrationEnabled",
        ] {
            #expect(!sheet.contains(needle), "the sheet still carries \(needle)")
        }
        for needle in ["public var learningMode", "public var audioNarrationEnabled"] {
            #expect(!model.contains(needle), "the model still offers \(needle), which no reader consumes")
        }
    }

    /// CL-113, invariant 29: the sheet says where its choices live.
    @Test("the per-book sheet says its preferences are saved on this device")
    func bookPreferencesSheetSaysDeviceLocal() throws {
        let sheet = try Self.librarySource("Views/BookPreferencesSheet.swift")
        let body = try #require(
            sheet.range(of: "public var body: some View {").map { String(sheet[$0.lowerBound...]) },
            "no body in the sheet"
        )
        let bodyEnd = body.range(of: "\n    }\n").map { String(body[..<$0.lowerBound]) } ?? body
        #expect(bodyEnd.contains("deviceLocalSection"), "the sheet body does not mount the device-local note")
        #expect(sheet.contains("These preferences are saved on this device"), "the device-local copy is gone")
        #expect(!sheet.contains("syncToServer"), "the sheet still fires a server sync")
        #expect(!sheet.contains("server sync"), "the sheet still describes a server sync")
    }

    /// CL-113, invariant 29: no per-book preference path reaches the network.
    /// `Endpoint.swift` (Networking, sibling-owned) keeps declaring the factory,
    /// and the three repository files are kept unused under the file ceiling
    /// (option 2); nothing else may name them, and nothing constructs the live one.
    @Test("per-book preferences make no network call")
    func perBookPreferencesMakeNoNetworkCall() {
        let files = Self.packageSources()
        #expect(files.count > 200, "the source scan covered only \(files.count) files")
        let declaresEndpoint = files.contains {
            $0.path == "Networking/Sources/Networking/Endpoint.swift" && $0.source.contains("patchBookPreferredVariant")
        }
        #expect(declaresEndpoint, "the scan cannot see the endpoint declaration, so it would see no caller either")
        let retained: Set<String> = [
            "Networking/Sources/Networking/Endpoint.swift",
            "LibraryFeature/Sources/LibraryFeature/Repository/BookPreferencesRepository.swift",
            "LibraryFeature/Sources/LibraryFeature/Repository/LiveBookPreferencesRepository.swift",
            "LibraryFeature/Sources/LibraryFeature/Repository/FakeBookPreferencesRepository.swift",
        ]
        var hits: [String] = []
        for file in files {
            if file.source.contains("LiveBookPreferencesRepository(") {
                hits.append("\(file.path) constructs the live repository")
            }
            guard !retained.contains(file.path) else { continue }
            for needle in ["BookPreferencesRepository", "patchBookPreferredVariant"] where file.source.contains(needle) {
                hits.append("\(file.path) names \(needle)")
            }
        }
        #expect(hits.isEmpty, "a per-book preference path can reach the network: \(hits)")
    }
}
