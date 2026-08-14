import Foundation
import Testing

/// R8 — the catalogs must actually compile, and the compiled table must
/// actually resolve.
///
/// The defect this suite exists for: at the base revision every committed
/// catalog compiled to **nothing**.
///
/// ```
/// $ xcrun xcstringstool compile -o /tmp/out ChapterFlow/Localizable.xcstrings
/// $ find /tmp/out -type f     # nothing. exit status 0.
/// ```
///
/// `xcstringstool compile` writes a `.strings` only for a string unit whose
/// state is `translated`, and `xcstringstool sync` — the extraction step —
/// leaves every entry bare or `new`. So 1,241 keys across five catalogs
/// produced no strings table at all, every `LocalizedStringKey` in the app
/// resolved by falling back to its own key, and English looked perfect while no
/// bundle lookup ever happened. `scripts/l10n-seal-source-language.py` (step 5
/// of `scripts/l10n-extract.sh`) is the fix; this is the lane that keeps it
/// fixed.
///
/// **What R8 proves and what it does not.** It proves the committed catalogs
/// compile to a strings table, and that Foundation resolves keys *through that
/// table* rather than by key fallback. It does **not** prove the table is
/// copied into `ChapterFlow.app` — that needs the full `xcodebuild` app build,
/// which is `scripts/l10n-verify.sh`'s job and is deliberately not in this
/// package-test lane. `docs/LOCALIZATION.md` §7 states the same boundary.
@Suite("Localization catalog")
struct LocalizationCatalogGuardTests {

    private static func repositoryRoot() throws -> URL {
        try #require(LocalizationScan.repositoryRoot, "repository root not found from #filePath")
    }

    // MARK: - R8a: the source language is sealed

    /// The cheap, always-runnable half: every entry carries a source-language
    /// string unit marked `translated`. This is the exact condition R8b then
    /// demonstrates is the one that governs emission.
    ///
    /// Fix a failure by running `scripts/l10n-seal-source-language.py`
    /// (or `scripts/l10n-extract.sh`, which ends with it) — never by deleting
    /// the assertion.
    @Test("every committed catalog seals its source language")
    func catalogsSealTheSourceLanguage() throws {
        let root = try Self.repositoryRoot()
        var unsealed: [String] = []
        var sealed = 0

        for relativePath in LocalizationScan.catalogPaths {
            let data = try Data(contentsOf: root.appendingPathComponent(relativePath))
            let json = try #require(
                try JSONSerialization.jsonObject(with: data) as? [String: Any],
                "\(relativePath) is not a JSON object"
            )
            let source = json["sourceLanguage"] as? String ?? "en"
            let strings = json["strings"] as? [String: Any] ?? [:]
            #expect(!strings.isEmpty, "\(relativePath) has no strings")

            for (key, entry) in strings {
                let states = Self.sourceStates(of: entry, language: source)
                if states.isEmpty || states.contains(where: { $0 != "translated" }) {
                    unsealed.append("\(relativePath): \(key.debugDescription) → \(states)")
                } else {
                    sealed += 1
                }
            }
        }

        #expect(
            unsealed.isEmpty,
            """
            \(unsealed.count) catalog entr(ies) would compile to nothing. \
            Run scripts/l10n-seal-source-language.py and commit the .xcstrings diff.
            \(unsealed.sorted().prefix(20).joined(separator: "\n"))
            """
        )
        #expect(sealed >= 1200, "expected every committed key, checked \(sealed)")
    }

    /// Source-language unit states of one catalog entry, plural/device
    /// variations included — a variation left `new` drops that category from
    /// the compiled table while its siblings emit.
    private static func sourceStates(of entry: Any, language: String) -> [String] {
        guard let entry = entry as? [String: Any],
              let localizations = entry["localizations"] as? [String: Any],
              let localization = localizations[language] as? [String: Any] else { return [] }
        return states(in: localization)
    }

    private static func states(in localization: [String: Any]) -> [String] {
        var found: [String] = []
        if let unit = localization["stringUnit"] as? [String: Any] {
            found.append(unit["state"] as? String ?? "missing")
        }
        if let variations = localization["variations"] as? [String: Any] {
            for kind in variations.values {
                for category in (kind as? [String: Any] ?? [:]).values {
                    found.append(contentsOf: states(in: category as? [String: Any] ?? [:]))
                }
            }
        }
        return found
    }

    // MARK: - R8b: the compile produces a real strings table

    @Test("every committed catalog compiles to a strings table")
    func catalogsCompileToAStringsTable() throws {
        let root = try Self.repositoryRoot()
        for relativePath in LocalizationScan.catalogPaths {
            try LocalizationCatalogCompile.withScratchDirectory { scratch in
                let output = try LocalizationCatalogCompile.compile(
                    catalog: root.appendingPathComponent(relativePath), into: scratch
                )
                let products = LocalizationCatalogCompile.products(in: output)
                #expect(
                    products.contains("en.lproj/Localizable.strings"),
                    "\(relativePath) compiled to \(products.isEmpty ? "NOTHING" : "\(products)")"
                )
                let table = try #require(
                    NSDictionary(contentsOf: output.appendingPathComponent("en.lproj/Localizable.strings"))
                        as? [String: String],
                    "\(relativePath): compiled table is not a strings plist"
                )
                #expect(!table.isEmpty, "\(relativePath) compiled to an empty table")
            }
        }
    }

    /// Every key in the app catalog reaches the compiled table. A catalog that
    /// emits *some* of its keys is worse than one that emits none, because the
    /// gap is invisible in English.
    @Test("the app catalog compiles every key it carries")
    func appCatalogCompilesEveryKey() throws {
        let root = try Self.repositoryRoot()
        let relativePath = LocalizationScan.catalogPaths[0]
        let data = try Data(contentsOf: root.appendingPathComponent(relativePath))
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let keys = Set((json?["strings"] as? [String: Any] ?? [:]).keys)

        try LocalizationCatalogCompile.withScratchDirectory { scratch in
            let output = try LocalizationCatalogCompile.compile(
                catalog: root.appendingPathComponent(relativePath), into: scratch
            )
            let table = try #require(
                NSDictionary(contentsOf: output.appendingPathComponent("en.lproj/Localizable.strings"))
                    as? [String: String]
            )
            let missing = keys.subtracting(table.keys).sorted()
            #expect(
                missing.isEmpty,
                "\(missing.count) key(s) did not reach the compiled table: \(missing.prefix(10))"
            )
            #expect(table.count >= 1_100, "compiled \(table.count) keys, expected the whole catalog")
        }
    }

    /// The control that makes R8a load-bearing: the *only* difference between a
    /// catalog that emits and one that does not is the unit's state. Without
    /// this, R8a asserts a rule nothing has shown to be the rule.
    @Test("a state:new entry compiles to nothing — which is why R8a exists")
    func unsealedEntriesCompileToNothing() throws {
        try LocalizationCatalogCompile.withScratchDirectory { scratch in
            for (state, expected) in [("new", false), ("translated", true)] {
                let catalog = scratch.appendingPathComponent("\(state)/Localizable.xcstrings")
                try LocalizationCatalogCompile.controlCatalog(state: state, at: catalog)
                let output = try LocalizationCatalogCompile.compile(
                    catalog: catalog, into: scratch.appendingPathComponent("out-\(state)")
                )
                let products = LocalizationCatalogCompile.products(in: output)
                #expect(
                    !products.isEmpty == expected,
                    "state: \(state) produced \(products) — the emission rule has changed, so R8a's premise needs re-measuring"
                )
            }
        }
    }

    // MARK: - R8c: the compiled table is what resolves at runtime

    /// The runtime half. `Bundle.localizedString(forKey:value:table:)` is the
    /// lookup a `LocalizedStringKey` performs; handing it a sentinel `value:`
    /// is what distinguishes a **table hit** from the key-fallback that made
    /// the original defect invisible — English rendered correctly either way.
    @Test("Foundation resolves keys through the compiled table, not by falling back")
    func compiledTableResolvesAtRuntime() throws {
        let root = try Self.repositoryRoot()
        try LocalizationCatalogCompile.withScratchDirectory { scratch in
            let output = try LocalizationCatalogCompile.compile(
                catalog: root.appendingPathComponent(LocalizationScan.catalogPaths[0]), into: scratch
            )
            let bundle = try #require(Bundle(path: output.path), "compiled output is not loadable")
            #expect(bundle.localizations.contains("en"))

            let sentinel = "\u{0}FELL-BACK-TO-THE-KEY"
            for key in ["Error", "Search books", "Continue"] {
                let resolved = bundle.localizedString(forKey: key, value: sentinel, table: "Localizable")
                #expect(resolved != sentinel, "\(key.debugDescription) is not in the compiled table")
            }

            // A key absent from the table returns the sentinel — proof the
            // assertions above are reading the table and not the key.
            #expect(
                bundle.localizedString(
                    forKey: "\u{0}definitely-not-a-key", value: sentinel, table: "Localizable"
                ) == sentinel
            )

            // And a key whose compiled VALUE differs from the key itself: the
            // positional rewrite `%@ %@` → `%1$@ %2$@` can only come from the
            // table, so a fallback could not produce it.
            #expect(
                bundle.localizedString(forKey: "%@ %@", value: sentinel, table: "Localizable") == "%1$@ %2$@"
            )
        }
    }
}
