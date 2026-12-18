// Render-guard snapshot tests for the Engagement dashboard screen.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (fed by `EngagementRepository.preview` — no network, no live
// clock) and asserts a non-empty bitmap. No reference image is committed, so it
// can't flake across renderer versions / CI hosts while still catching layout
// traps and crashes across the light / dark / Dynamic-Type / device-size
// matrix. See docs/VISUAL-QA.md.
//
// ⚠️ Main-actor cooperation. `ImageRenderer` renders synchronously on the main
// actor. This bundle also contains many async `@MainActor` model tests that
// `load()` then wait a fixed interval before asserting. If a full matrix pass
// held the main actor in one greedy default-priority block it would starve
// those model tests inside their wait window and they'd observe un-settled
// state (the same shared-resource contention that produced the debounce /
// AVPlayer flakes). To stay a good citizen of the parallel bundle each render
// runs on a **`.background`-priority** main-actor task that we `await`: the
// suite yields the main actor between renders and the scheduler always prefers
// the model tests' default-priority work at every boundary, so their loads
// finish on time. The suite is also `.serialized` so its own renders never pile
// up on each other.

import SwiftUI
import Testing
@testable import EngagementFeature

// MARK: - Shared render-guard harness

/// Renders `view` off-screen on a background-priority main-actor task and
/// asserts a bitmap is produced. Running at `.background` priority guarantees
/// the scheduler prefers any ready default-priority work (the async model
/// tests) whenever they compete for the main actor.
@MainActor
private func assertRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize = RenderDevice.phone
) async {
    let rendered = await Task(priority: .background) { @MainActor in
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2
#if canImport(AppKit)
        return renderer.nsImage != nil
#else
        return renderer.uiImage != nil
#endif
    }.value
    #expect(rendered, label)
}

private enum RenderDevice {
    static let se = CGSize(width: 320, height: 568)
    static let phone = CGSize(width: 393, height: 852)
    static let proMax = CGSize(width: 440, height: 956)
    static let ipad = CGSize(width: 834, height: 1112)
}

@MainActor
private func assertMatrix<V: View>(_ name: String, _ make: () -> V) async {
    let cells: [(String, AnyView)] = [
        ("light", AnyView(make().environment(\.colorScheme, .light))),
        ("dark", AnyView(make().environment(\.colorScheme, .dark))),
        ("XS type", AnyView(make().environment(\.dynamicTypeSize, .xSmall))),
        ("AX5 type", AnyView(make().environment(\.dynamicTypeSize, .accessibility5))),
        ("iPhone SE", AnyView(make())),
        ("Pro Max", AnyView(make())),
        ("iPad", AnyView(make())),
        ("RTL", AnyView(make().environment(\.layoutDirection, .rightToLeft)))
    ]
    let sizes: [String: CGSize] = [
        "iPhone SE": RenderDevice.se, "Pro Max": RenderDevice.proMax, "iPad": RenderDevice.ipad
    ]
    for (variant, view) in cells {
        // Hand the main actor back between renders so any co-scheduled model
        // test's async `load()` gets a guaranteed window to settle.
        try? await Task.sleep(for: .milliseconds(2))
        await assertRenders(view, "\(name) — \(variant)", size: sizes[variant] ?? RenderDevice.phone)
    }
}

// MARK: - Dashboard

@MainActor
@Suite("Engagement — render guards", .serialized)
struct EngagementRenderGuardTests {

    @Test("DashboardView renders across the matrix (loaded)")
    func loadedMatrix() async {
        await assertMatrix("Dashboard (loaded)") {
            NavigationStack {
                DashboardView(model: DashboardModel(repository: .preview))
            }
        }
    }
}

// MARK: - Copy guards (NL-app-store-submission-21, V2-09)

extension EngagementRenderGuardTests {

    /// NL-app-store-submission-21. The commitment screen once said "Research
    /// shows specifying *when*, *where*, and *how* you'll act doubles
    /// follow-through." The app cites no source for that, and App Review reads an
    /// unsourced, quantified efficacy claim as a misleading one.
    ///
    /// The scan covers every string literal on a shipping line of every
    /// `Packages/*/Sources` Swift file, single-line and `"""` multi-line, which
    /// is a superset of the `Text` literals a reader sees. `#if DEBUG` regions
    /// (their `#else` is scanned) and `#Preview` blocks are excluded, and so are
    /// comments. It refuses a scan that reaches no files, or that does not reach
    /// the file the claim lived in.
    @Test("no shipping copy makes an unsourced efficacy claim (Research shows / studies show / doubles / N×)")
    func createCommitmentMakesNoUnsourcedEfficacyClaim() throws {
        let files = try EfficacyClaimScan.shippingSources()
        #expect(files.count >= 500, "expected every Packages/*/Sources Swift file, scanned \(files.count)")
        #expect(
            files.contains("Packages/EngagementFeature/Sources/EngagementFeature/Commitments/CreateCommitmentView.swift"),
            "the scan must reach CreateCommitmentView.swift"
        )
        var literalCount = 0
        var claims: [String] = []
        for file in files {
            for literal in try EfficacyClaimScan.literals(in: file) {
                literalCount += 1
                if let phrase = EfficacyClaimScan.claim(in: literal.text) {
                    claims.append("\(file):\(literal.line): \(phrase.debugDescription) in \(literal.text.debugDescription)")
                }
            }
        }
        #expect(literalCount >= 2000, "expected the shipping string literals, found \(literalCount)")
        #expect(claims.isEmpty, "unsourced efficacy claim(s) in shipping copy:\n\(claims.joined(separator: "\n"))")
    }

    /// The matcher's own controls, run through the same literal pipeline as the
    /// repository walk: it must catch each claim shape and must not trip on the
    /// audio speed labels (`1×`, `1.25×`), interpolated rates or the shipped copy.
    @Test("the efficacy-claim matcher catches every claim shape and spares speed labels")
    func efficacyClaimMatcherControls() {
        let source = """
        struct Control: View {
            var body: some View {
                Text("Research shows specifying *when*, *where*, and *how* you'll act doubles follow-through.")
                Text("Studies show readers remember more.") // a comment saying doubles is not copy
                Text("Planning makes you 2× more likely to finish.")
                Text("Readers finish 3x more books.")
                Text(\"\"\"
                Planning doubles your odds.
                \"\"\")
                Text("1×"); Text("1.25×"); Text("\\(rate)×"); Text(String(format: "%.1f×", speed))
                Text("Planning when, where and how you'll act makes it easier to follow through.")
            }
        }
        #if DEBUG
        let debugOnly = "Research shows nothing here ships."
        #endif
        #Preview {
            Text("Studies show previews are not copy.")
        }
        """
        let found = EfficacyClaimScan.literals(inContents: source).compactMap { EfficacyClaimScan.claim(in: $0.text) }
        #expect(found.map { $0.lowercased() } == ["research shows", "studies show", "2× more", "3x more", "doubles"])
    }

    // MARK: V2-09 — W2-SURFACES copy goes through String(localized:)

    /// A copy-returning body and the number of `String(localized:` calls it
    /// must hold (one per string it hands back), so a scan that reaches nothing
    /// cannot pass.
    private struct CopySite {
        let file: String
        let anchor: String
        let localized: Int
    }

    private static let copySites = [
        CopySite(file: "Repository/EngagementFreshness.swift",
                 anchor: "static func text(freshness:", localized: 3),
        CopySite(file: "FlowPoints/ShopPurchaseOutcome.swift",
                 anchor: "public var message: String {", localized: 7),
        CopySite(file: "FlowPoints/ShopPurchaseOutcome.swift",
                 anchor: "private static func failureText(", localized: 1),
        CopySite(file: "Commitments/CreateCommitmentView.swift",
                 anchor: "private func save() async {", localized: 2),
        CopySite(file: "Badges/BadgeCatalog.swift",
                 anchor: "static func unnamedLabel(for badgeId:", localized: 3),
    ]

    /// A string literal handed back as copy: returned, assigned, coalesced,
    /// opened in a closure, given to `title:` or `message:`, or standing alone.
    private static let bareCopyLiteral = try! NSRegularExpression(
        pattern: #"(?:\breturn\s+|\?\?\s*|\{\s*|[^=!<>]=\s*|\btitle:\s*|\bmessage:\s*|^\s*)""#,
        options: [.anchorsMatchLines]
    )

    /// The brace-balanced body that opens on the first line containing `anchor`.
    private static func body(of anchor: String, in source: String) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains(anchor) }) else { return nil }
        var depth = 0
        var opened = false
        var taken: [String] = []
        for line in lines[start...] {
            taken.append(line)
            depth += line.filter { $0 == "{" }.count
            depth -= line.filter { $0 == "}" }.count
            if line.contains("{") { opened = true }
            if opened && depth <= 0 { break }
        }
        return taken.joined(separator: "\n")
    }

    private static func bareCopyLines(in body: String) -> [String] {
        body.components(separatedBy: "\n").filter { line in
            let code = EfficacyClaimScan.codeOnly(line)
            return bareCopyLiteral.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil
        }
    }

    @Test("the freshness line, shop outcomes, commitment failures and badge labels go through String(localized:)")
    func engagementSurfaceCopyIsLocalized() throws {
        let root = try #require(EfficacyClaimScan.repositoryRoot, "repository root not found from #filePath")
        let sources = root.appendingPathComponent("Packages/EngagementFeature/Sources/EngagementFeature")
        for site in Self.copySites {
            let source = try String(contentsOf: sources.appendingPathComponent(site.file), encoding: .utf8)
            let body = try #require(Self.body(of: site.anchor, in: source), "\(site.file): no `\(site.anchor)`")
            let bare = Self.bareCopyLines(in: body)
            #expect(bare.isEmpty, "\(site.file) `\(site.anchor)` hands back bare literals:\n\(bare.joined(separator: "\n"))")
            let localized = body.components(separatedBy: "String(localized:").count - 1
            #expect(localized == site.localized, "\(site.file) `\(site.anchor)`: \(localized) String(localized:) sites")
        }
    }

    @Test("the copy scan catches returned, assigned, coalesced and closure literals")
    func engagementCopyScanCatchesBareLiterals() {
        let control = """
        func text() -> String? {
            let asOf = freshness.map { "As of \\(date)" }
            return asOf.map { String(localized: "Couldn't refresh. \\($0)") } ?? "Couldn't refresh."
        }
        var message: String {
            switch self {
            case .a: return "You already own this item."
            case .b: return message ?? String(localized: "Reach the required tier to buy this item.")
            case .c: return String(localized: "Fine")
            }
        }
        func save() {
            errorMessage = "Not saved. \\(message)"
            errorMessage = refusal.message
            guard value == "x" else { return }
        }
        """
        #expect(Self.bareCopyLines(in: control).count == 4)
    }

    @Test("the English of the freshness line and the shop outcomes is unchanged")
    func engagementSurfaceEnglishIsUnchanged() {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let stamp = at.formatted(date: .abbreviated, time: .shortened)
        #expect(EngagementFreshnessNote.text(freshness: nil, refreshFailed: true) == "Couldn't refresh.")
        #expect(EngagementFreshnessNote.text(freshness: EngagementFreshness(fetchedAt: at, isFromCache: true),
                                             refreshFailed: false) == "As of \(stamp)")
        #expect(EngagementFreshnessNote.text(freshness: EngagementFreshness(fetchedAt: at, isFromCache: false),
                                             refreshFailed: true) == "Couldn't refresh. As of \(stamp)")
        #expect(EngagementFreshnessNote.text(freshness: EngagementFreshness(fetchedAt: at, isFromCache: false),
                                             refreshFailed: false) == nil)

        let outcomes: [(ShopPurchaseOutcome, String)] = [
            (.purchased(itemId: "i", balance: 40), "Purchased. Your balance is now 40 Insight Points."),
            (.purchasedDetailsUnavailable,
             "The shop accepted your purchase, but its reply couldn't be read. Check your balance before buying anything else."),
            (.alreadyOwned, "You already own this item."),
            (.tierRequired(message: nil), "Reach the required tier to buy this item."),
            (.tierRequired(message: "Reach Gold first."), "Reach Gold first."),
            (.insufficientPoints, "You don't have enough Insight Points for this item yet."),
            (.invalidItem, "This item isn't available anymore."),
            (.notConfirmed,
             "We couldn't confirm the purchase. Check your balance once you're back online before trying again."),
            (.failed(message: "Server said no."), "Server said no."),
        ]
        for (outcome, english) in outcomes {
            #expect(outcome.message == english, "\(outcome)")
        }
    }
}

// MARK: - Efficacy-claim scan

/// A self-contained source walk for ``EngagementRenderGuardTests/createCommitmentMakesNoUnsourcedEfficacyClaim()``.
/// It reduces each file to the lines that ship, the way `LocalizationScan`
/// (DesignSystemTests) does, then lifts out the string literals on them.
enum EfficacyClaimScan {

    struct Literal {
        let line: Int
        let text: String
    }

    enum ScanError: Error, CustomStringConvertible {
        case noRepositoryRoot
        var description: String { "repository root not resolvable from #filePath" }
    }

    /// `<root>/Packages/EngagementFeature/Tests/EngagementFeatureTests/EngagementRenderGuardTests.swift`.
    static let repositoryRoot: URL? = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        let marker = url.appendingPathComponent("ChapterFlow.xcodeproj")
        return FileManager.default.fileExists(atPath: marker.path) ? url : nil
    }()

    /// Every Swift file under `Packages/<package>/Sources`, repository-relative.
    static func shippingSources() throws -> [String] {
        guard let root = repositoryRoot else { throw ScanError.noRepositoryRoot }
        let packages = root.appendingPathComponent("Packages")
        let names = try FileManager.default.contentsOfDirectory(atPath: packages.path)
        var results: [String] = []
        for name in names.sorted() {
            let sources = packages.appendingPathComponent(name).appendingPathComponent("Sources")
            guard let walker = FileManager.default.enumerator(atPath: sources.path) else { continue }
            for case let relative as String in walker {
                if relative.split(separator: "/").contains(".build") {
                    walker.skipDescendants()
                    continue
                }
                if relative.hasSuffix(".swift") { results.append("Packages/\(name)/Sources/\(relative)") }
            }
        }
        return results
    }

    static func literals(in relativePath: String) throws -> [Literal] {
        guard let root = repositoryRoot else { throw ScanError.noRepositoryRoot }
        return literals(inContents: try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8))
    }

    /// The string literals on shipping lines: `#if DEBUG` regions (but not
    /// their `#else`) and `#Preview` blocks are dropped first, then comments.
    static func literals(inContents contents: String) -> [Literal] {
        var result: [Literal] = []
        var multiline: (line: Int, text: [String])?
        var inBlockComment = false
        for (number, line) in liveLines(contents) {
            if var open = multiline {
                if line.contains("\"\"\"") {
                    result.append(Literal(line: open.line, text: open.text.joined(separator: "\n")))
                    multiline = nil
                } else {
                    open.text.append(line)
                    multiline = open
                }
                continue
            }
            var code = line
            if inBlockComment {
                guard let end = code.range(of: "*/") else { continue }
                code = String(code[end.upperBound...])
                inBlockComment = false
            }
            let scanned = singleLineLiterals(code)
            result += scanned.texts.map { Literal(line: number, text: $0) }
            if scanned.opensMultiline { multiline = (number, []) }
            if scanned.opensBlockComment { inBlockComment = true }
        }
        return result
    }

    /// The line with its comment and string-literal contents removed.
    static func codeOnly(_ line: String) -> String {
        var result = ""
        var inLiteral = false
        var escaped = false
        var previous: Character?
        for character in line {
            if inLiteral {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" {
                    inLiteral = false
                    result.append(character)
                }
                continue
            }
            if character == "/" && previous == "/" { result.removeLast(); return result }
            if character == "\"" { inLiteral = true }
            result.append(character)
            previous = character
        }
        return result
    }

    /// The literals one code line holds, and whether it opens a `"""` literal
    /// or a `/*` comment that runs past the end of the line.
    private struct LineLiterals {
        var texts: [String] = []
        var opensMultiline = false
        var opensBlockComment = false
    }

    private static func singleLineLiterals(_ line: String) -> LineLiterals {
        let characters = Array(line)
        var texts: [String] = []
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "/" && index + 1 < characters.count {
                if characters[index + 1] == "/" { break }
                if characters[index + 1] == "*" {
                    let rest = String(characters[(index + 2)...])
                    guard let end = rest.range(of: "*/") else {
                        return LineLiterals(texts: texts, opensBlockComment: true)
                    }
                    index += 2 + rest.distance(from: rest.startIndex, to: end.upperBound)
                    continue
                }
            }
            guard character == "\"" else { index += 1; continue }
            if index + 2 < characters.count && characters[index + 1] == "\"" && characters[index + 2] == "\"" {
                return LineLiterals(texts: texts, opensMultiline: true)
            }
            var text = ""
            var escaped = false
            index += 1
            while index < characters.count {
                let inner = characters[index]
                if escaped { text.append(inner); escaped = false } else if inner == "\\" {
                    text.append(inner)
                    escaped = true
                } else if inner == "\"" { break } else { text.append(inner) }
                index += 1
            }
            texts.append(text)
            index += 1
        }
        return LineLiterals(texts: texts)
    }

    /// Source lines that ship: `#if DEBUG` regions and `#Preview` blocks removed.
    private static func liveLines(_ contents: String) -> [(Int, String)] {
        let lines = contents.components(separatedBy: "\n")
        var result: [(Int, String)] = []
        var conditionalStack: [Bool] = []
        var debugDepth = 0
        var index = 0
        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#Preview") {
                var depth = 0
                var opened = false
                while index < lines.count {
                    depth += lines[index].filter { $0 == "{" }.count
                    depth -= lines[index].filter { $0 == "}" }.count
                    if lines[index].contains("{") { opened = true }
                    index += 1
                    if opened && depth <= 0 { break }
                }
                continue
            }
            if trimmed.hasPrefix("#if") {
                let isDebug = trimmed == "#if DEBUG" || trimmed.hasPrefix("#if DEBUG ")
                conditionalStack.append(isDebug)
                if isDebug { debugDepth += 1 }
            } else if trimmed.hasPrefix("#else") || trimmed.hasPrefix("#elseif") {
                if let wasDebug = conditionalStack.last, wasDebug {
                    debugDepth -= 1
                    conditionalStack[conditionalStack.count - 1] = false
                }
            } else if trimmed.hasPrefix("#endif") {
                if let wasDebug = conditionalStack.popLast(), wasDebug { debugDepth -= 1 }
            } else if debugDepth == 0 {
                result.append((index + 1, lines[index]))
            }
            index += 1
        }
        return result
    }

    /// An efficacy claim the app cannot source: "research shows", "studies
    /// show", "doubles", or a bare `N×` / `Nx` multiplier followed by a word
    /// ("2× more likely"). A speed label (`1.25×`) stands alone, so it is spared.
    private static let claimPattern = try! NSRegularExpression(
        pattern: #"\bresearch\s+shows\b|\bstudies\s+show\b|\bdoubles\b|(?<![\w.])\d+(?:\.\d+)?\s?[×xX]\s+\p{L}+"#,
        options: [.caseInsensitive]
    )

    static func claim(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = claimPattern.firstMatch(in: text, range: range),
              let found = Range(match.range, in: text) else { return nil }
        return String(text[found])
    }
}
