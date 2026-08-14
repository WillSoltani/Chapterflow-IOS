import SwiftUI
import Testing

#if canImport(AppKit)
import AppKit
#endif

// MARK: - Probe errors

enum LayoutProbeError: Error, CustomStringConvertible {
    /// The host cannot render, so no layout claim can be made here. This is a
    /// failure, never a silent pass: `unknown != empty`.
    case unsupportedHost
    case renderFailed(String)

    var description: String {
        switch self {
        case .unsupportedHost:
            return "LayoutProbe needs AppKit's ImageRenderer; this host cannot measure layout, "
                + "so the pseudo-locale layout claim is UNMEASURED here rather than satisfied."
        case .renderFailed(let what):
            return "ImageRenderer produced no image for \(what)"
        }
    }
}

// MARK: - Layout probe

/// Measures what SwiftUI's own layout engine does with a string, so a
/// truncation/overflow claim is a measurement rather than an opinion.
///
/// `ImageRenderer` renders its content at the content's *ideal* size, so the
/// resulting image size is the size SwiftUI would give that text under the
/// supplied width proposal and font.
@MainActor
enum LayoutProbe {

    static func size<V: View>(_ view: V, describing what: String) throws -> CGSize {
#if canImport(AppKit)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        guard let image = renderer.nsImage else {
            throw LayoutProbeError.renderFailed(what)
        }
        return image.size
#else
        _ = view
        _ = what
        throw LayoutProbeError.unsupportedHost
#endif
    }

    /// Height the text needs when it is offered exactly `width` points.
    ///
    /// The font carries the type size. `DynamicTypeSize` is **inert on macOS**
    /// (proved by `L0`), so a size the reader can actually reach is expressed as
    /// the point size iOS gives that text style — see `LocalizationTypeScale`.
    static func height(of text: String, font: Font, width: CGFloat) throws -> CGFloat {
        try size(
            Text(verbatim: text)
                .font(font)
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true),
            describing: "height of \(text.prefix(24))…"
        ).height
    }

    /// Height under the `DynamicTypeSize` *environment*, which is what an iOS
    /// host would honour. Used only to prove whether this host honours it.
    static func environmentHeight(
        of text: String,
        font: Font,
        width: CGFloat,
        typeSize: DynamicTypeSize
    ) throws -> CGFloat {
        try size(
            Text(verbatim: text)
                .font(font)
                .frame(width: width, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.dynamicTypeSize, typeSize),
            describing: "environment height of \(text.prefix(24))…"
        ).height
    }

    /// Width the text needs on one unwrapped line.
    static func width(of text: String, font: Font) throws -> CGFloat {
        try size(
            Text(verbatim: text)
                .font(font)
                .fixedSize(),
            describing: "width of \(text.prefix(24))…"
        ).width
    }

    /// Width an SF Symbol occupies at this size — measured, because at an
    /// accessibility size the leading icon takes room the text then does not
    /// get, and guessing it would make every badge width fictional.
    static func iconWidth(_ systemName: String, font: Font) throws -> CGFloat {
        try size(
            Image(systemName: systemName)
                .font(font)
                .fixedSize(),
            describing: "icon \(systemName)"
        ).width
    }
}

// MARK: - Source modifier chain

/// The modifier chain a SwiftUI expression carries, read from source.
///
/// This is how the clipping check reaches the `Text` that actually renders a
/// surface's copy — which is **not** always where the literal is written. In
/// `ReviewsView` the `startBlockedMessage` sentence is built by a
/// `String`-returning helper forty lines below the `Text(message)` that renders
/// it, so a chain read from the literal inspected a `switch` body that can never
/// hold a view modifier, and passed whatever that `Text` carried.
///
/// **Exactly what this reads, and therefore what it cannot see.** The chain is
/// the remainder of the anchor's own line plus the run of following lines whose
/// first non-space character is `.` — how this repository formats every chain.
/// So a clipper is out of scope when it is applied to an **enclosing container**
/// (SwiftUI propagates `lineLimit` down the view tree, but finding the enclosing
/// view needs a view-tree parse, not a line scan), when it arrives through a
/// shared `ViewModifier`, or when a blank line breaks the chain before it.
/// `docs/LOCALIZATION.md` §7B states those bounds rather than implying none.
///
/// Everything it *can* see it is proved to see: `clipDetectionSeesEveryWrappingSurface`
/// plants each clipper at each registered surface's anchor, in both placements,
/// and requires the rule to fire.
enum SourceModifierChain {

    /// Textual forms of the three modifiers that can make expanded copy
    /// truncate rather than wrap.
    static let clippingModifiers = ["lineLimit(", "minimumScaleFactor(", "truncationMode("]

    enum AnchorError: Error, CustomStringConvertible {
        case notFound(anchor: String, file: String)
        case notUnique(anchor: String, file: String, count: Int)

        var description: String {
            switch self {
            case .notFound(let anchor, let file):
                return "\(file): no `\(anchor)` to anchor a modifier-chain read to. The render "
                    + "site moved or was reformatted (a `Text(` split across lines will not "
                    + "match). Re-quote it in the register's `renderSite` — never drop the check."
            case .notUnique(let anchor, let file, let count):
                return "\(file): `\(anchor)` appears \(count) times outside comments, so a "
                    + "modifier-chain read cannot tell which one renders the surface. Quote a "
                    + "longer, unique anchor in the register's `renderSite`."
            }
        }
    }

    /// Whole-line comments removed, so an anchor quoted in prose cannot be
    /// mistaken for the call site — `ReviewsView` documents `Text(message)` in a
    /// doc comment, which would otherwise make that anchor ambiguous. Only lines
    /// whose first non-space characters are `//` are dropped, so this can never
    /// truncate a string literal (a `"https://…"` stays intact).
    static func strippingWholeLineComments(_ contents: String) -> String {
        contents
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                line.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("//") ? "" : String(line)
            }
            .joined(separator: "\n")
    }

    /// The single range of `anchor` in `contents`, or a failure naming why the
    /// check could not be performed. Never a silent skip: an anchor that cannot
    /// be located is an unmeasured surface, not a clean one.
    static func anchorRange(
        of anchor: String, in source: String, file: String
    ) throws -> Range<String.Index> {
        let ranges = source.ranges(of: anchor)
        guard let range = ranges.first else {
            throw AnchorError.notFound(anchor: anchor, file: file)
        }
        guard ranges.count == 1 else {
            throw AnchorError.notUnique(anchor: anchor, file: file, count: ranges.count)
        }
        return range
    }

    static func chain(after anchor: String, in contents: String, file: String) throws -> String {
        let source = strippingWholeLineComments(contents)
        let range = try anchorRange(of: anchor, in: source, file: file)
        var lines = source[range.upperBound...]
            .split(separator: "\n", omittingEmptySubsequences: false)
            .makeIterator()
        var chain = lines.next().map(String.init) ?? ""
        while let line = lines.next() {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard trimmed.first == "." else { break }
            chain += "\n" + trimmed
        }
        return chain
    }

    /// Which clipping modifiers the expression at `anchor` carries.
    static func clippers(on anchor: String, in contents: String, file: String) throws -> [String] {
        let chain = try chain(after: anchor, in: contents, file: file)
        return clippingModifiers.filter { chain.contains($0) }
    }

    /// `contents` with `modifier` written onto `anchor` the way a developer
    /// would — so the control drives the shipping detector over a realistic
    /// violation rather than over a copy of the detector's own assumptions.
    static func planting(
        _ modifier: String, on anchor: String, in contents: String, sameLine: Bool, file: String
    ) throws -> String {
        var source = strippingWholeLineComments(contents)
        let range = try anchorRange(of: anchor, in: source, file: file)
        source.replaceSubrange(
            range, with: anchor + (sameLine ? modifier : "\n            " + modifier)
        )
        return source
    }
}

// MARK: - Source-literal → rendered-copy

/// Turns a Swift source literal into the text a reader actually sees, so the
/// register can quote the source verbatim (which makes it checkable against the
/// file) and still be measured.
///
/// Two deterministic substitutions, applied identically to the shipped copy and
/// to the copy it replaced so any residual error cancels in the comparison:
///
/// 1. `\(anything)` becomes `88` — a two-digit worst case. A ternary
///    interpolation (`\(n == 1 ? "" : "s")`) resolves to its **longer** branch,
///    which is what the old hand-branched plurals were.
/// 2. `^[…](inflect: true)` unwraps to its span with the regular English plural
///    applied to the counted noun (`88 grade` → `88 grades`), because the count
///    substituted in step 1 is plural. Every noun in the register is regular;
///    this reproduces the *length* the reader sees and makes no claim about
///    morphology, which Foundation owns at runtime.
enum SourceCopy {

    static func rendered(_ literal: String) -> String {
        unwrapInflection(substituteInterpolations(literal))
    }

    static func substituteInterpolations(_ literal: String) -> String {
        let interpolation = /\\\(([^()]*)\)/
        var result = ""
        var cursor = literal.startIndex
        for match in literal.matches(of: interpolation) {
            result += literal[cursor..<match.range.lowerBound]
            result += resolve(String(match.output.1))
            cursor = match.range.upperBound
        }
        result += literal[cursor...]
        return result
    }

    private static func resolve(_ expression: String) -> String {
        let ternary = /\?\s*"([^"]*)"\s*:\s*"([^"]*)"/
        if let match = expression.firstMatch(of: ternary) {
            let first = String(match.output.1)
            let second = String(match.output.2)
            return first.count >= second.count ? first : second
        }
        return "88"
    }

    static func unwrapInflection(_ text: String) -> String {
        let markup = /\^\[([^\]]*)\]\(inflect:\s*true\)/
        return text.replacing(markup) { match in pluralizeFinalWord(String(match.output.1)) }
    }

    /// Regular English plural on the last word of the counted noun phrase, so
    /// `88 review grade` reads `88 review grades` — the length the reader gets.
    static func pluralizeFinalWord(_ span: String) -> String {
        guard let lastSpace = span.lastIndex(of: " ") else { return span + "s" }
        let noun = span[span.index(after: lastSpace)...]
        guard !noun.isEmpty, noun.allSatisfy({ $0.isLetter }) else { return span }
        return span + "s"
    }
}
