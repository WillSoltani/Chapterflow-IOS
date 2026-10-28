import Foundation
import Testing

/// W4-WIDGETS-INTENTS stage 3 (CL-102, CL-166): the widget target's design
/// tokens, its type, and its Dynamic Island expanded layouts.
///
/// `ChapterflowWidgets` cannot link DesignSystem (RF4) and cannot run under
/// `swift test`, so these are source reads, pinned from the package that
/// already owns the widget's App Group guards. Each test reads the real files
/// at the repository root and fails when the property it names stops holding:
///
/// - the accent the widgets and Live Activities draw resolves to DesignSystem's
///   light value in light mode and its dark value in dark mode, defined in one
///   place (Invariant 20, red-team S);
/// - no widget source sets a fixed point size, and every font the token file
///   defines is a Dynamic Type text style (Invariant 21, red-team S);
/// - the expanded Dynamic Island renders the reviewed `ReadingExpandedView` and
///   `StreakExpandedView`, and the W1 VoiceOver labels survive (Invariant 24,
///   red-team U);
/// - no widget button runs a control intent that opens the app and routes
///   nowhere: each one goes where its label says (stage 4).
@Suite("Widget design token mirror")
struct WidgetDesignTokenMirrorTests {

    static let tokenFile = "ChapterflowWidgets/WidgetDesignTokens.swift"
    static let designSystemColors = "Packages/DesignSystem/Sources/DesignSystem/Color+CF.swift"

    // MARK: - Invariant 20: one adaptive accent, mirrored exactly

    @Test("the widget accent is DesignSystem's light value in light mode and its dark value in dark mode")
    func widgetAccentMatchesDesignSystemInBothSchemes() throws {
        let system = try AppGroupSurfaceGuardTests.source(at: Self.designSystemColors)
        let tokens = try AppGroupSurfaceGuardTests.source(at: Self.tokenFile)

        let systemLight = try Self.rgb(named: "cfAccentLightRGB", type: "CFAccentRGB", in: system)
        let systemDark = try Self.rgb(named: "cfAccentDarkRGB", type: "CFAccentRGB", in: system)
        let widgetLight = try Self.rgb(named: "accentLightRGB", type: "WidgetRGB", in: tokens)
        let widgetDark = try Self.rgb(named: "accentDarkRGB", type: "WidgetRGB", in: tokens)

        #expect(widgetLight == systemLight, "light accent drifted from Color+CF.swift")
        #expect(widgetDark == systemDark, "dark accent drifted from Color+CF.swift")
        // Two schemes are only two answers if DesignSystem gives two.
        #expect(systemLight != systemDark)

        // The colour the views draw picks between the two by the render trait.
        // A single fixed RGB here is the defect this package fixed.
        let compact = Self.compacted(Self.strippingComments(tokens))
        let accent = try #require(
            Self.declaration(of: "staticletcfWidgetAccent=", in: compact),
            "WidgetDesignTokens.swift no longer declares Color.cfWidgetAccent"
        )
        #expect(accent.hasPrefix("Color(uiColor:UIColor{"), "the accent is not trait-resolved")
        #expect(accent.contains("traits.userInterfaceStyle==.dark"))
        #expect(accent.contains("WidgetPalette.accentRGB(isDark:"))
        #expect(accent.firstMatch(of: try Regex("red:[0-9]")) == nil, "the accent hard-codes a component")
        #expect(compact.contains("isDark?accentDarkRGB:accentLightRGB"))

        // One definition site: no other widget file carries its own copy of an
        // RGB colour (the Live Activity's private `cfAccent` was one).
        var scanned = 0
        for (path, text) in try Self.widgetSources() where path != Self.tokenFile {
            scanned += 1
            let code = Self.compacted(Self.strippingComments(text))
            #expect(!code.contains("Color(red:"), "\(path) defines its own RGB colour")
            #expect(!code.contains("staticletcfAccent"), "\(path) defines its own accent")
            #expect(!code.contains("staticletcfWidgetAccent"), "\(path) redefines the accent")
            #expect(!code.contains("staticletcfWidgetFlame"), "\(path) redefines the flame")
        }
        #expect(scanned >= 9, "the widget scan read \(scanned) files; the target has more")
    }

    // MARK: - Invariant 21: Dynamic Type only

    @Test("no widget or Live Activity source sets a fixed system font size")
    func noWidgetSourceUsesAFixedSystemFontSize() throws {
        let sources = try Self.widgetSources()
        #expect(sources.keys.contains(Self.tokenFile))
        #expect(sources.count >= 10, "the widget scan read \(sources.count) files; the target has more")

        // design-lint's font_system_size pattern, verbatim.
        let lintPattern = try Regex(#"\.font\(\.system\(|Font\.system\("#)
        for (path, text) in sources {
            let code = Self.compacted(text)
            #expect(!code.contains("system(size:"), "\(path) uses a fixed point size")
            #expect(!code.contains("systemFont(ofSize:"), "\(path) uses a fixed UIFont size")
            if path != Self.tokenFile {
                #expect(
                    text.firstMatch(of: lintPattern) == nil,
                    "\(path) builds a system font outside the token file"
                )
            }
        }

        // Every font the token file defines is a text style: the first
        // argument of each `Font.system(` is a `.textStyle` or the `style`
        // parameter, never a size.
        let tokens = Self.strippingComments(try #require(sources[Self.tokenFile]))
        let firstArgument = try Regex(#"Font\.system\(\s*([^,)\s]+)"#)
        let calls = tokens.matches(of: firstArgument)
        #expect(!calls.isEmpty, "the token file defines no fonts to check")
        for call in calls {
            let argument = String(call.output[1].substring ?? "")
            #expect(
                argument.hasPrefix(".") || argument == "style",
                "token font takes '\(argument)', not a text style"
            )
        }

        // A hero numeral must still fit its family at large text sizes.
        for (path, text) in sources where path != Self.tokenFile {
            let lines = text.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains(".font(.widgetHeroNumeral)") {
                let following = lines[(index + 1)..<min(lines.count, index + 4)].joined()
                #expect(
                    following.contains(".minimumScaleFactor("),
                    "\(path):\(index + 1) draws a hero numeral with no scale limit"
                )
            }
        }
    }

    // MARK: - Invariant 24: the reviewed expanded layouts ship

    @Test("the Dynamic Island expanded regions render the reviewed expanded views")
    func dynamicIslandExpandedRegionsRenderTheReviewedViews() throws {
        let cases = [
            ("ChapterflowWidgets/ReadingSessionLiveActivity.swift", "ReadingExpandedView"),
            ("ChapterflowWidgets/StreakAtRiskLiveActivity.swift", "StreakExpandedView"),
        ]
        for (path, view) in cases {
            let text = Self.strippingComments(try AppGroupSurfaceGuardTests.source(at: path))
            #expect(text.components(separatedBy: "struct \(view): View").count == 2, "\(path) lost \(view)")

            let start = try #require(text.range(of: "DynamicIsland {"), "\(path) has no DynamicIsland builder")
            let end = try #require(
                text.range(of: "} compactLeading:", range: start.upperBound..<text.endIndex),
                "\(path) has no compactLeading after its expanded regions"
            )
            let expanded = String(text[start.upperBound..<end.lowerBound])
            #expect(expanded.contains("DynamicIslandExpandedRegion("), "\(path) has no expanded region")
            #expect(
                Self.compacted(expanded).contains("\(view)(context:context)"),
                "\(path): the expanded presentation does not render \(view)"
            )
            // The old inline content is what the reviewed view replaced.
            for inline in ["Text(", "Image(", "Label(", "ProgressView(", "RoundedRectangle(", "VStack(", "HStack("] {
                #expect(!expanded.contains(inline), "\(path) inlines \(inline) in its expanded regions again")
            }
        }

        // The W1 VoiceOver labels on the reading compact views (CL-172).
        let reading = try AppGroupSurfaceGuardTests.source(at: cases[0].0)
        let compact = Self.compacted(reading)
        #expect(compact.contains(".accessibilityElement(children:.ignore).accessibilityLabel(summary)"))
        #expect(compact.contains(".accessibilityLabel(glyphLabel)"))
    }

    // MARK: - A widget control goes where its label says

    /// The Continue Reading and Next Review widgets drew a "Continue Reading" /
    /// "Review Now" button that ran `StartReadingControlIntent` /
    /// `StartReviewControlIntent`. Both intents only open the app and route
    /// nowhere, so the button intercepted the tap that `.widgetURL` would have
    /// sent to the book or to Reviews. A home-screen widget button may not run
    /// either control intent; the medium card opens its book through a `Link`
    /// to the same owned deep link, and the small review card leaves the whole
    /// tap to its `chapterflow://review` URL.
    @Test("no widget button runs a control intent that routes nowhere")
    func widgetButtonsGoWhereTheirLabelsSay() throws {
        let controlFiles: Set = ["ChapterflowWidgets/ControlWidgets.swift", "ChapterflowWidgets/ControlWidgetIntents.swift"]
        var scanned = 0
        for (path, text) in try Self.widgetSources() where !controlFiles.contains(path) {
            scanned += 1
            let code = Self.compacted(Self.strippingComments(text))
            #expect(!code.contains("Button(intent:StartReadingControlIntent"), "\(path) runs the inert start-reading intent")
            #expect(!code.contains("Button(intent:StartReviewControlIntent"), "\(path) runs the inert review intent")
        }
        #expect(scanned >= 9, "the widget scan read \(scanned) files; the target has more")

        let continueCard = Self.compacted(Self.strippingComments(
            try AppGroupSurfaceGuardTests.source(at: "ChapterflowWidgets/ContinueReadingWidget.swift")
        ))
        #expect(continueCard.contains("Link(destination:link)"), "the Continue Reading button does not open the book")
        #expect(continueCard.contains(".widgetURL(deepLink)"))
        // Not comment-stripped: the URL's own `//` would cut the line.
        let reviewCard = Self.compacted(
            try AppGroupSurfaceGuardTests.source(at: "ChapterflowWidgets/NextReviewWidget.swift")
        )
        #expect(reviewCard.contains(#".widgetURL(URL(string:"chapterflow://review"))"#))
    }

    // MARK: - Helpers

    /// Every `.swift` file under `ChapterflowWidgets`, keyed by repo-relative path.
    static func widgetSources() throws -> [String: String] {
        let root = try AppGroupSurfaceGuardTests.repositoryRoot()
        let widgets = root.appending(path: "ChapterflowWidgets", directoryHint: .isDirectory)
        let walker = try #require(FileManager.default.enumerator(at: widgets, includingPropertiesForKeys: nil))
        var sources: [String: String] = [:]
        for case let url as URL in walker where url.pathExtension == "swift" {
            let relative = "ChapterflowWidgets/" + url.path(percentEncoded: false)
                .replacingOccurrences(of: widgets.path(percentEncoded: false), with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            sources[relative] = try String(contentsOf: url, encoding: .utf8)
        }
        return sources
    }

    struct RGB: Equatable, CustomStringConvertible {
        let red: Double
        let green: Double
        let blue: Double
        var description: String { "(\(red), \(green), \(blue))" }
    }

    enum MirrorFailure: Error { case declarationNotFound(String) }

    /// The numbers in `<name> = <type>(red: r, green: g, blue: b)`.
    static func rgb(named name: String, type: String, in source: String) throws -> RGB {
        let pattern = try Regex(
            "\(name)\\s*=\\s*\(type)\\(\\s*red:\\s*([0-9.]+),\\s*green:\\s*([0-9.]+),\\s*blue:\\s*([0-9.]+)\\s*\\)"
        )
        guard let match = source.firstMatch(of: pattern),
              let red = match.output[1].substring.flatMap({ Double($0) }),
              let green = match.output[2].substring.flatMap({ Double($0) }),
              let blue = match.output[3].substring.flatMap({ Double($0) })
        else { throw MirrorFailure.declarationNotFound(name) }
        return RGB(red: red, green: green, blue: blue)
    }

    /// The compacted text from `marker` up to the next `static` declaration.
    static func declaration(of marker: String, in compact: String) -> String? {
        guard let start = compact.range(of: marker) else { return nil }
        let rest = compact[start.upperBound...]
        let end = rest.range(of: "static")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    static func compacted(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    /// Drops `//` line comments, so a comment naming a view or a value never
    /// satisfies (or trips) a check about code.
    static func strippingComments(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            guard let range = line.range(of: "//") else { return line }
            return String(line[..<range.lowerBound])
        }.joined(separator: "\n")
    }
}
