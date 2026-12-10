import DesignSystem
import Fixtures
import Foundation
import Models
import SwiftUI
import Testing
@testable import LibraryFeature
#if canImport(AppKit)
import AppKit
#endif

/// The book card offers two controls, open and save, and VoiceOver must meet
/// them as two controls in reading order (NL-codex-reconcile-10).
///
/// A `Button` inside another `Button`'s label is not its own accessibility
/// element in the order the card is read: VoiceOver met the save control out of
/// order, and the open element carried no way to save. So the card lays the two
/// controls out as siblings, and the open element also carries a named action
/// ("Save book" / "Remove from saved") that calls the same `onSave`.
///
/// Both tests are written so they compile against the card as it was before
/// the split, and fail there on what the card does rather than on a missing
/// symbol:
/// - the nesting is read from the source, because the composition of a view
///   body is not observable from a package test any other way;
/// - the save decision is read from the card value itself (`Mirror`), so
///   reverting the view leaves the test compiling and failing on the decision.
///
/// What this suite does NOT prove, and what does: that VoiceOver actually
/// offers the action and that a finger on the bookmark reaches it is runtime
/// behaviour. `IPadContextJourneyTests.testTappingACatalogCardOpensBookDetail`
/// and `CentralLoopJourneyTests` drive the rendered card.
@MainActor
@Suite("Book card — open and save are sibling controls with a named Save action")
struct BookCardAccessibilityTests {

    // MARK: - Nesting

    @Test("no Button sits inside another Button in BookCardView, and the scan is not vacuous")
    func bookCardSaveIsNotNestedInTheOpenControl() throws {
        let source = try BookCardSource.load()
        let buttons = source.buttonExpressions()

        // Refuse to pass on a scan that measured nothing: the open control and
        // the save control must both be found as Buttons.
        #expect(!buttons.isEmpty, "the scan found no Button in BookCardView.swift; it measured nothing")
        #expect(
            buttons.contains { $0.text.hasPrefix("Button(action: openBook)") },
            "the scan did not find the open control, Button(action: openBook)"
        )
        #expect(
            buttons.contains { $0.text.hasPrefix("Button(action: bookmarkAction)") },
            "the scan did not find the save control, Button(action: bookmarkAction)"
        )

        for outer in buttons {
            for inner in buttons where inner.range != outer.range {
                let nested = outer.range.contains(inner.range.lowerBound)
                #expect(
                    !nested,
                    """
                    A Button sits inside another Button: \
                    `\(inner.text.prefix(40))…` is inside `\(outer.text.prefix(40))…`
                    """
                )
            }
        }
    }

    // MARK: - The named Save action

    @Test("the save title follows isSaved, is absent without onSave, and the open element and the save control both read it")
    func bookCardSaveActionMatchesStateAndOnlyExistsWithOnSave() throws {
        let book = try #require(Fixtures.books.first, "the fixture catalog must not be empty")

        let unsaved = BookCardView(book: book, isSaved: false, onSave: {}, onTap: {})
        let saved = BookCardView(book: book, isSaved: true, onSave: {}, onTap: {})
        let noSave = BookCardView(book: book, isSaved: true, onSave: nil, onTap: {})

        #expect(SaveDecision.read(unsaved) == .title("Save book"))
        #expect(SaveDecision.read(saved) == .title("Remove from saved"))
        #expect(
            SaveDecision.read(noSave) == .noAction,
            "a card offered no save carries no Save action, rather than one that does nothing"
        )

        // The decision is only worth something if the view reads it. The open
        // element's named action and the save control's label must both come
        // from it, and the action must call the same closure the control does.
        let source = try BookCardSource.load()
        let open = try #require(
            source.buttonExpressions().first { $0.text.hasPrefix("Button(action: openBook)") },
            "the open control, Button(action: openBook), was not found"
        )
        let openChain = source.modifierChain(after: open.range.upperBound)
        let actions = openChain.first { $0.hasPrefix(".accessibilityActions") }
        #expect(actions != nil, "the open element carries no named accessibility action")
        if let actions {
            #expect(actions.contains("saveActionTitle"), "the named action's title is not the card's save decision")
            #expect(actions.contains("bookmarkAction"), "the named action does not call the save control's own action")
        }

        let save = try #require(
            source.buttonExpressions().first { $0.text.hasPrefix("Button(action: bookmarkAction)") },
            "the save control, Button(action: bookmarkAction), was not found"
        )
        let saveChain = source.modifierChain(after: save.range.upperBound)
        #expect(
            saveChain.contains { $0.hasPrefix(".accessibilityLabel") && $0.contains("saveActionTitle") },
            "the save control's label is not the card's save decision"
        )
        // Stacked over the open control in a List row, a `.plain` save button
        // lost the tap to the open control on iPad Pro 13-inch (M5)
        // (IPadContextJourneyTests.testTappingACatalogCardOpensBookDetail,
        // "Book Detail to stay closed"); `.borderless` keeps the tap its own.
        // That journey is the behavioural pin; this keeps the style from
        // drifting back between UI-lane runs.
        #expect(
            saveChain.contains(".buttonStyle(.borderless)"),
            "the save control is not .borderless; as .plain over the open control its tap opened Book Detail"
        )
    }

    // MARK: - The save control's touch target (CL-133)

    #if canImport(AppKit)
    /// Lays the production card out in a window and returns the tap-target
    /// regions it reported (`cfTapTarget()`), as the renderer sized them.
    private func tapTargets(_ card: BookCardView, size: DynamicTypeSize) async throws -> [CGSize] {
        _ = NSApplication.shared
        let probe = CardTapTargetProbe()
        let host = NSHostingView(rootView: card
            .frame(width: 390)
            .dynamicTypeSize(size)
            .onPreferenceChange(CFTapTargetRegionsKey.self) { regions in
                MainActor.assumeIsolated { probe.regions = regions }
            })
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 400), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        return probe.regions
    }

    @Test("the card's save control measures at least 44x44 pt, at default and AX5", arguments: [
        DynamicTypeSize.large, .accessibility5,
    ])
    func bookCardSaveControlMeetsTheTouchMinimum(size: DynamicTypeSize) async throws {
        let book = try #require(Fixtures.books.first, "the fixture catalog must not be empty")
        let regions = try await tapTargets(BookCardView(book: book, isSaved: false, onSave: {}, onTap: {}), size: size)
        #expect(regions.count == 1, "expected the save control's one tap target, got \(regions)")
        for region in regions {
            #expect(region.width >= 44 && region.height >= 44, "the save control measures \(region) pt at \(size)")
        }

        // A card offered no save draws no save control, so it reports no target.
        let noSave = try await tapTargets(BookCardView(book: book, isSaved: false, onSave: nil, onTap: {}), size: size)
        #expect(noSave.isEmpty)
    }
    #endif

    // MARK: - The card is a labelled container

    @Test("the card's root stack is an accessibility container the card's label announces, around both controls")
    func bookCardIsALabelledContainerAroundBothControls() throws {
        // The split made the save control the open control's sibling, so it no
        // longer had an ancestor that announced itself. The accessibility
        // matrix names a control by its nearest labelled ancestor, and without
        // one it keyed the save control by its tree path: the routed
        // undersized-target rows `id:bookmark in "<card label>"`
        // (`AccessibilityLedger.bookCardSaveControl`, CL-133) stopped matching
        // and the same defect came back unrouted. A container labelled with the
        // card's own label restores that key without nesting the controls.
        let source = try BookCardSource.load()
        let stacks = source.callExpressions(named: "ZStack")
        #expect(stacks.count == 1, "expected the card's one root ZStack, found \(stacks.count)")
        let root = try #require(stacks.first, "the card's root ZStack was not found")

        let buttons = source.buttonExpressions()
        let open = try #require(buttons.first { $0.text.hasPrefix("Button(action: openBook)") })
        let save = try #require(buttons.first { $0.text.hasPrefix("Button(action: bookmarkAction)") })
        #expect(root.range.contains(open.range.lowerBound), "the open control is not inside the card's root stack")
        #expect(root.range.contains(save.range.lowerBound), "the save control is not inside the card's root stack")

        let chain = source.modifierChain(after: root.range.upperBound)
        let element = chain.firstIndex { $0.replacingOccurrences(of: " ", with: "") == ".accessibilityElement(children:.contain)" }
        let label = chain.firstIndex { $0.replacingOccurrences(of: " ", with: "") == ".accessibilityLabel(accessibilityLabel)" }
        #expect(element != nil, "the card's root stack is not an accessibility container (.accessibilityElement(children: .contain))")
        #expect(label != nil, "the card's root stack does not carry the card's accessibility label")
        if let element, let label {
            #expect(element < label, "the label must name the container, so it comes after .accessibilityElement(children: .contain)")
        }
        // `.contain`, never `.combine` or `.ignore`: either would fold the two
        // controls into one element and lose the save control and its order.
        #expect(
            !chain.contains { $0.contains(".combine") || $0.contains(".ignore") },
            "the card's root stack merges its children; open and save must stay two elements"
        )
    }
}

@MainActor
private final class CardTapTargetProbe {
    var regions: [CGSize] = []
}

// MARK: - Reading the decision off the card value

/// What a card value stores as its save decision, read through `Mirror` so the
/// test compiles whether or not the card has one.
private enum SaveDecision: Equatable {
    /// The card stores no `saveActionTitle` at all.
    case notStored
    /// It stores one, and it is `nil`: no Save action.
    case noAction
    /// It stores one with this localization key.
    case title(String)
    /// It stores something that is not an optional `LocalizedStringResource`.
    case unexpected(String)

    static func read(_ card: BookCardView) -> SaveDecision {
        guard let child = Mirror(reflecting: card).children.first(where: { $0.label == "saveActionTitle" }) else {
            return .notStored
        }
        let optional = Mirror(reflecting: child.value)
        guard optional.displayStyle == .optional else {
            return .unexpected(String(describing: type(of: child.value)))
        }
        guard let wrapped = optional.children.first?.value else { return .noAction }
        guard let resource = wrapped as? LocalizedStringResource else {
            return .unexpected(String(describing: type(of: wrapped)))
        }
        return .title(resource.key)
    }
}

// MARK: - Source scan

/// `BookCardView.swift` with comments and string-literal contents blanked out,
/// so a brace, a parenthesis or the word `Button` in prose cannot move a range.
private struct BookCardSource {
    struct Expression {
        let range: Range<Int>
        let text: String
    }

    let chars: [Character]

    static func load(filePath: String = #filePath) throws -> BookCardSource {
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../Sources/LibraryFeature/Views/Components/BookCardView.swift")
            .standardizedFileURL
        let raw = try String(contentsOf: url, encoding: .utf8)
        return BookCardSource(chars: Self.blankCommentsAndStrings(Array(raw)))
    }

    /// Every `Button(` / `Button {` call, with the range its arguments and
    /// trailing closures (including `label:`) cover.
    func buttonExpressions() -> [Expression] {
        callExpressions(named: "Button")
    }

    /// Every `<name>(` / `<name> {` call, with the range its arguments and
    /// trailing closures cover.
    func callExpressions(named name: String) -> [Expression] {
        var result: [Expression] = []
        var index = 0
        while index < chars.count {
            if isWord(name, at: index) {
                var cursor = skipSpace(from: index + name.count)
                if cursor < chars.count, chars[cursor] == "(" || chars[cursor] == "{" {
                    cursor = endOfCall(from: cursor)
                    result.append(Expression(range: index..<cursor, text: String(chars[index..<cursor])))
                }
            }
            index += 1
        }
        return result
    }

    /// The `.modifier(...)` / `.modifier { ... }` calls chained directly onto
    /// the expression that ends at `start`, each as text.
    func modifierChain(after start: Int) -> [String] {
        var chain: [String] = []
        var cursor = skipSpace(from: start)
        while cursor < chars.count, chars[cursor] == "." {
            var end = cursor + 1
            while end < chars.count, chars[end].isLetter || chars[end].isNumber || chars[end] == "_" { end += 1 }
            end = endOfCall(from: skipSpace(from: end))
            chain.append(String(chars[cursor..<end]))
            cursor = skipSpace(from: end)
        }
        return chain
    }

    // MARK: Scanning helpers

    private func isWord(_ word: String, at index: Int) -> Bool {
        let letters = Array(word)
        guard index + letters.count <= chars.count, Array(chars[index..<index + letters.count]) == letters else {
            return false
        }
        let before = index == 0 ? " " : chars[index - 1]
        let after = index + letters.count < chars.count ? chars[index + letters.count] : " "
        return !(before.isLetter || before.isNumber || before == "_" || before == ".")
            && !(after.isLetter || after.isNumber || after == "_")
    }

    private func skipSpace(from index: Int) -> Int {
        var cursor = index
        while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
        return cursor
    }

    /// From an opening `(` or `{`, the index past the call's argument list and
    /// every trailing closure, labelled (`label: { }`) or not.
    private func endOfCall(from index: Int) -> Int {
        var cursor = index
        if cursor < chars.count, chars[cursor] == "(" { cursor = matching(from: cursor) }
        while true {
            let next = skipSpace(from: cursor)
            if next < chars.count, chars[next] == "{" {
                cursor = matching(from: next)
                continue
            }
            var label = next
            while label < chars.count, chars[label].isLetter { label += 1 }
            if label > next, label < chars.count, chars[label] == ":" {
                let brace = skipSpace(from: label + 1)
                if brace < chars.count, chars[brace] == "{" {
                    cursor = matching(from: brace)
                    continue
                }
            }
            return cursor
        }
    }

    /// The index past the bracket that closes the one at `index`.
    private func matching(from index: Int) -> Int {
        let open = chars[index]
        let close: Character = open == "(" ? ")" : "}"
        var depth = 0
        var cursor = index
        while cursor < chars.count {
            if chars[cursor] == open { depth += 1 }
            if chars[cursor] == close {
                depth -= 1
                if depth == 0 { return cursor + 1 }
            }
            cursor += 1
        }
        return chars.count
    }

    /// Replaces comment text and string-literal contents with spaces, keeping
    /// newlines and the quotes, so offsets and structure are preserved.
    private static func blankCommentsAndStrings(_ input: [Character]) -> [Character] {
        var out = input
        var index = 0
        func blank(_ position: Int) { if out[position] != "\n" { out[position] = " " } }
        while index < input.count {
            let rest = input.count - index
            if rest >= 2, input[index] == "/", input[index + 1] == "/" {
                while index < input.count, input[index] != "\n" { blank(index); index += 1 }
            } else if rest >= 2, input[index] == "/", input[index + 1] == "*" {
                while index < input.count, !(input[index] == "*" && index + 1 < input.count && input[index + 1] == "/") {
                    blank(index); index += 1
                }
                if index < input.count { blank(index); blank(index + 1); index += 2 }
            } else if input[index] == "\"" {
                let triple = rest >= 3 && input[index + 1] == "\"" && input[index + 2] == "\""
                let quoteLength = triple ? 3 : 1
                index += quoteLength
                while index < input.count {
                    if input[index] == "\\" {
                        blank(index)
                        if index + 1 < input.count { blank(index + 1) }
                        index += 2
                        continue
                    }
                    let closes = triple
                        ? (input.count - index >= 3 && input[index] == "\"" && input[index + 1] == "\"" && input[index + 2] == "\"")
                        : input[index] == "\""
                    if closes { index += quoteLength; break }
                    blank(index)
                    index += 1
                }
            } else {
                index += 1
            }
        }
        return out
    }
}
