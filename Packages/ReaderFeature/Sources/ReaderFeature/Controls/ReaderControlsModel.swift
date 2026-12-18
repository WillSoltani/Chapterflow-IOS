import Foundation
import Observation
import Models
import Persistence
import CoreKit

// MARK: - A measured reading position

/// Where the reader is, in the content they are reading it in.
///
/// Both halves travel together on purpose. The percentage the product shows, the
/// chapter-end flag and the quiz CTA are all `blockIndex / blockCount`, and a
/// depth or tone switch changes the second half while deliberately preserving
/// the first — so a consumer that watched only the index went stale silently and
/// disagreed with the scrubber next to it.
public struct ReaderPosition: Equatable, Sendable {

    /// The block the reader has been measured to be at the top of.
    public let blockIndex: Int

    /// How many blocks the chapter has in its current depth and tone.
    public let blockCount: Int

    public init(blockIndex: Int, blockCount: Int) {
        self.blockIndex = blockIndex
        self.blockCount = blockCount
    }
}

/// Manages the interactive state of the reader control surface.
///
/// Owns the active depth variant and tone selection, re-resolves chapter
/// content instantly via `ChapterContentResolver` on every switch (no network
/// required), and persists selections per-book via `BookReadingPreferences`.
///
/// `pendingScrollAnchor` is set to the saved block index each time content
/// is rebuilt; the hosting scroll view consumes it to restore position.
@Observable
@MainActor
public final class ReaderControlsModel {

    // MARK: - Configuration (not observed)

    @ObservationIgnored private let chapter: Chapter
    public let bookId: String
    public let variantFamily: VariantFamily
    @ObservationIgnored public let preferences: AppPreferences
    @ObservationIgnored private let store: KeyValueStore
    @ObservationIgnored private let workPermit: SessionWorkPermit
    @ObservationIgnored private let resolver: ChapterContentResolver
    @ObservationIgnored private let builder: ReaderContentBuilder

    // MARK: - Content state

    /// The ordered block array for the current depth and tone selection.
    public private(set) var blocks: [ReaderBlock]

    /// How `blocks` divide into pages for paginated reading.
    ///
    /// Held next to `blocks` and rebuilt with them so the page a reader is on
    /// and the block index the rest of the app measures positions in are the
    /// same mapping, read from one place.
    public private(set) var pagination: ReaderPagination

    /// The fully-resolved chapter for the current depth and tone selection.
    public private(set) var resolvedChapter: ResolvedChapter

    // MARK: - Selection state

    /// The user's active depth variant.
    /// Use `switchVariant(_:currentTopIndex:)` to change it.
    public private(set) var selectedVariant: VariantKey

    /// The user's active tone.
    /// Use `switchTone(_:currentTopIndex:)` to change it.
    public private(set) var selectedTone: ToneKey

    // MARK: - UI state

    /// Whether the control toolbar is currently visible.
    public var isToolbarVisible = true

    /// Whether focus mode (chrome-hidden reading) is active.
    public var isFocusModeActive = false

    /// The current reading mode (continuous scroll or paginated).
    public var readingMode: ReadingMode = .scroll

    /// The page paginated reading is **selected** on.
    ///
    /// A request, never a position. It is what `TabView` last selected from a
    /// swipe, or what a seek last asked for — and a seek's ask is not a promise
    /// that the pager adopted it. Nothing derives the reader's progress from
    /// this; ``currentTopBlockIndex`` is measured from the page that actually
    /// renders (``ReaderVisiblePageProbe``). It lives here rather than in the
    /// view's `@State` so that the ask is observable: a seek that stops asking is
    /// a seek that has quietly died, which is exactly how
    /// `READER-PAGEMODE-POSITION-DEAD` shipped.
    public internal(set) var selectedPage = 0

    /// Whether the appearance panel sheet is currently presented.
    public var isAppearancePanelPresented = false

    /// The reader's typeface choice — durable, account-scoped, one owner.
    /// See ``ReaderTypographySettings``.
    public let typography: ReaderTypographySettings

    /// The open "take me to the passage that answer cited" request — the cited
    /// block and the report budget it is waiting through. See
    /// ``ReaderCitationJump``.
    ///
    /// **Outside the observable surface, deliberately.** This value moves on
    /// every block the reader crosses, because ``reportVisibleTopBlock(_:)``
    /// feeds each measured position to it; observed, that would invalidate every
    /// view that read it once per block, for as long as somebody is reading. The
    /// reading column is such a view and it is deliberately non-lazy, so the cost
    /// is a full rebuild of every row and every geometry probe per block
    /// (`READER-WASH-WEDGE`, docs/PerfBudget.md). Nothing renders from it; what
    /// renders is ``citationWash``.
    ///
    /// **What holds the attribute, precisely.**
    /// `ReaderCraftTests.theCitationRequestIsNotObservable` — and only that
    /// test. Observation registers per keypath, so the tests that read
    /// ``citationWash`` stay green with the attribute removed (measured); they
    /// are held by the property split, not by this line. Run that one before
    /// touching it.
    @ObservationIgnored private(set) var citationRequest = ReaderCitationJump()

    /// The armed citation wash — the **only** part of a citation jump the view
    /// layer observes, and the only part it needs. See
    /// ``ReaderCitationJump/Wash``.
    ///
    /// Written exclusively by ``publishCitationWash()``, by **assignment** and
    /// never by an in-place mutation — which is the distinction the whole fix
    /// turns on. See that method.
    public private(set) var citationWash = ReaderCitationJump.Wash.none

    /// Whether the book-preferences sheet should be presented.
    /// `ReaderView` forwards it to `ReaderModel.onShowBookPreferences`.
    public var isBookPreferencesPanelPresented = false

    /// Whether the toolbar draws "Book reading preferences": `true` exactly while
    /// the reader's host has a preferences destination (`ReaderModel` keeps it in
    /// step with `onShowBookPreferences`), so the button never fires into nothing.
    public var offersBookPreferences = false

    // MARK: - Scroll restoration

    /// Set by `switchVariant` and `switchTone` after blocks are rebuilt.
    /// The view should scroll to this index (already clamped to the new
    /// block count) and then call `clearPendingAnchor()`.
    public var pendingScrollAnchor: Int?

    /// The block measured before the reading column changed width, held while
    /// the seek that re-anchors to it is pending (Invariant 8, CL iPad lane).
    /// Set by ``columnWidthWillChange()`` / ``columnWidthDidChange(from:to:)``;
    /// released by ``clearPendingAnchor()``.
    public private(set) var widthChangeAnchor: Int?
    /// `false` from a width change until ``columnWidthDidSettle()``: the column
    /// may still be re-flowing (the sidebar animates in), so crossings are held.
    @ObservationIgnored private var widthChangeSettled = true

    // MARK: - Scroll progress tracking

    /// The index of the block the reader is currently at the top of.
    ///
    /// Written **only** by ``reportVisibleTopBlock(_:)``, which is the app's one
    /// sink for a measured reader position. `ReaderView` observes it and calls
    /// `ReaderModel.didScrollToBlock`, which banks reading time and schedules
    /// the durable position write — so a second writer would be a second owner
    /// of the reader's progress, which is what READTIME-01 exists to prevent.
    public private(set) var currentTopBlockIndex: Int = 0

    /// Records where the reader has been **measured** to be.
    ///
    /// Every way the reader moves ends here and nowhere else: a gesture scroll,
    /// any of the four writers of ``pendingScrollAnchor`` (the chapter scrubber,
    /// the saved-position restore, the highlights list's jump-to-note, and a
    /// depth or tone switch), and a page turn in paginated reading.
    ///
    /// The value must come from the reader's **rendered position** — the block
    /// that is actually at the top of the reading column, or the first block of
    /// the page actually on screen. It is never the block a seek *asked* for:
    /// a seek that is clamped, refused or overshot would otherwise publish a
    /// position the reader is not at (AGENTS §3 — never display or store a value
    /// the app has not measured).
    ///
    /// - Parameter index: The measured top block index. Clamped into the current
    ///   block array; ignored entirely when there are no blocks, because
    ///   "unknown" is not "block 0".
    public func reportVisibleTopBlock(_ index: Int) {
        guard !blocks.isEmpty else { return }
        // A column re-flowing under a width change is not the reader moving:
        // until the seek back to the held block has run, a block crossing the
        // line was put there by the re-flow, not by reading.
        if widthChangeAnchor != nil, pendingScrollAnchor != nil || !widthChangeSettled { return }
        let clamped = max(0, min(index, blocks.count - 1))
        guard clamped != currentTopBlockIndex else { return }
        currentTopBlockIndex = clamped
        // A citation jump is waiting on a *measured* landing, not on the seek it
        // asked for. This is the one place a landing exists, so it is the one
        // place the wash can honestly be armed. The request itself is not
        // observable, so the overwhelmingly common case — no jump open, `observe`
        // returns at its first `guard` — invalidates nothing at all.
        citationRequest.observe(measuredBlockIndex: clamped)
        publishCitationWash()
    }

    /// Where the reader has been measured to be, **and in how much chapter**.
    ///
    /// A block index on its own is not a position: the same index is a different
    /// place in the chapter once a depth or tone switch has rebuilt the blocks
    /// under it. `ReaderModel` derives the read percentage, the chapter-end flag
    /// and the quiz CTA from this pair, so a switch that changes the denominator
    /// moves them exactly as a scroll that changes the numerator does. Observing
    /// only the index left the progress bar and the CTA reading a percentage of
    /// a chapter length that no longer existed while the scrubber, derived live,
    /// read the true one — two numbers for one position, on one screen.
    public var measuredPosition: ReaderPosition {
        ReaderPosition(blockIndex: currentTopBlockIndex, blockCount: blocks.count)
    }

    /// Fraction of the chapter read (0…1), derived from scroll position.
    /// Anchored on block indices so it survives font-size and theme changes.
    public var readPercent: Double {
        guard !blocks.isEmpty else { return 0 }
        // When the last block is the topmost visible item, percent = 1.0.
        return min(1.0, Double(currentTopBlockIndex + 1) / Double(blocks.count))
    }

    /// Estimated minutes of reading remaining, or `nil` when unavailable.
    /// Computed from the chapter's declared reading time and current progress.
    public var timeLeftMinutes: Int? {
        let total = resolvedChapter.readingTimeMinutes
        guard total > 0 else { return nil }
        let remaining = Double(total) * (1.0 - readPercent)
        return max(0, Int(remaining.rounded()))
    }

    // MARK: - Depth hint (P6.4)

    /// The server-recommended depth variant for this reader.
    /// `nil` hides the hint slot. Set by `ReaderModel` after loading the depth recommendation.
    public var recommendedVariant: VariantKey?

    /// One-line rationale explaining the depth recommendation.
    /// Only meaningful when `recommendedVariant` is non-nil.
    public var recommendedRationale: String?

    // MARK: - Init

    /// Creates a model for the given chapter.
    ///
    /// - Parameters:
    ///   - chapter: The fully-loaded chapter with all `contentVariants`.
    ///   - bookId: Used to key per-book preference storage.
    ///   - variantFamily: Determines which depth labels are shown.
    ///   - preferences: Global reading preferences (appearance defaults).
    ///   - store: Key-value store for per-book persistence.
    public init(
        chapter: Chapter,
        bookId: String,
        variantFamily: VariantFamily,
        preferences: AppPreferences,
        store: KeyValueStore = KeyValueStore(),
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        self.chapter = chapter
        self.bookId = bookId
        self.variantFamily = variantFamily
        self.preferences = preferences
        self.store = store
        self.workPermit = workPermit
        self.resolver = ChapterContentResolver()
        self.builder = ReaderContentBuilder()
        // The same account-scoped store and the same permit the per-book depth
        // and tone selections are written through: one durability story for the
        // reader's settings, not two.
        self.typography = ReaderTypographySettings(store: store, workPermit: workPermit)

        let (initVariant, initTone) = Self.savedSelection(bookId: bookId, store: store, preferences: preferences)

        let resolved = ChapterContentResolver().resolve(
            chapter: chapter,
            selectedVariant: initVariant,
            selectedTone: initTone
        )

        self.selectedVariant = initVariant
        self.selectedTone = initTone
        self.resolvedChapter = resolved
        let initialBlocks = ReaderContentBuilder().build(from: resolved)
        self.blocks = initialBlocks
        self.pagination = ReaderPagination(blocks: initialBlocks)
    }

    // MARK: - Switching depth / tone

    /// Switches to a new depth variant, preserving the reader's scroll position.
    ///
    /// Content is re-resolved synchronously from in-memory variant data —
    /// no network call is made. Sets `pendingScrollAnchor` for the view to
    /// consume after the block array is laid out.
    ///
    /// - Parameters:
    ///   - newVariant: The variant to switch to. No-op if already selected
    ///     or if the variant is `.unknown`.
    ///   - currentTopIndex: The block index at the top of the scroll view.
    public func switchVariant(_ newVariant: VariantKey, currentTopIndex: Int) {
        guard newVariant != selectedVariant, !newVariant.isUnknown else { return }
        selectedVariant = newVariant
        rebuildContent(preservingTopIndex: currentTopIndex)
        persistPreferences()
    }

    /// Switches to a new tone, preserving the reader's scroll position.
    ///
    /// Content is re-resolved synchronously — no network call is made.
    /// Block structure is identical across tone switches; the text content
    /// changes in place and SwiftUI preserves scroll position naturally.
    /// `pendingScrollAnchor` is still set for the paginated mode.
    ///
    /// - Parameters:
    ///   - newTone: The tone to switch to. No-op if already selected or `.unknown`.
    ///   - currentTopIndex: The block index at the top of the scroll view.
    public func switchTone(_ newTone: ToneKey, currentTopIndex: Int) {
        guard newTone != selectedTone, !newTone.isUnknown else { return }
        selectedTone = newTone
        rebuildContent(preservingTopIndex: currentTopIndex)
        persistPreferences()
    }

    /// Applies this book's saved depth and tone — the `BookReadingPreferences`
    /// entry the book-preferences sheet writes — at the reader's measured
    /// position, exactly as a toolbar switch would. Writes nothing back: the sheet
    /// already saved them, and a reset there must stay a reset.
    public func adoptSavedBookPreferences() {
        let (variant, tone) = Self.savedSelection(bookId: bookId, store: store, preferences: preferences)
        let changeVariant = variant != selectedVariant && !variant.isUnknown
        let changeTone = tone != selectedTone && !tone.isUnknown
        guard changeVariant || changeTone else { return }
        if changeVariant { selectedVariant = variant }
        if changeTone { selectedTone = tone }
        rebuildContent(preservingTopIndex: currentTopBlockIndex)
    }

    /// Per-book saved preferences take priority; otherwise the global ones.
    /// `DepthVariant` / `ReadingTone` raw values match `VariantKey` / `ToneKey`'s.
    private static func savedSelection(
        bookId: String,
        store: KeyValueStore,
        preferences: AppPreferences
    ) -> (VariantKey, ToneKey) {
        if let saved = store.value(BookReadingPreferences.self, forKey: BookReadingPreferences.storageKey(for: bookId)) {
            return (VariantKey(rawValue: saved.variantKeyRaw), ToneKey(rawValue: saved.toneKeyRaw))
        }
        return (VariantKey(rawValue: preferences.depthVariant.rawValue), ToneKey(rawValue: preferences.readingTone.rawValue))
    }

    // MARK: - UI actions

    /// Toggles the toolbar visibility.
    /// Wrap the call in `withAnimation` from the view for a smooth slide/fade.
    public func toggleToolbar() {
        isToolbarVisible.toggle()
    }

    /// Toggles focus mode (hides all reading chrome).
    ///
    /// Entering focus mode also hides the toolbar. Exiting restores it.
    /// Everything else this flag hides belongs to the host: the navigation and
    /// status bars, the progress chrome, and the chapter-end panel — see
    /// ``ReaderControlSurface`` for the full list a host owes this flag.
    /// Wrap the call in `withAnimation` from the view for a smooth transition.
    public func toggleFocusMode() {
        isFocusModeActive.toggle()
        isToolbarVisible = !isFocusModeActive
    }

    /// Signals that the view has consumed `pendingScrollAnchor`.
    public func clearPendingAnchor() {
        pendingScrollAnchor = nil
        if widthChangeSettled { widthChangeAnchor = nil }
    }

    // MARK: - Column width changes

    /// The reading column is about to change width (the contents sidebar
    /// opening or closing beside it): re-anchor to the block measured BEFORE
    /// the change, through ``pendingScrollAnchor`` like every other seek. Called
    /// ahead of the layout that re-flows the chapter, so the held block is a
    /// measurement the re-flow has not touched yet.
    public func columnWidthWillChange() {
        guard !blocks.isEmpty else { return }
        let held = widthChangeAnchor ?? currentTopBlockIndex
        widthChangeAnchor = held
        widthChangeSettled = false
        // A seek already in flight is where the reader asked to go; keep it.
        if pendingScrollAnchor == nil { pendingScrollAnchor = held }
    }

    /// The column has finished changing width (the view times the layout
    /// animation): seek once more to the held block, which the re-flow may have
    /// moved again after the first seek; the hold ends when that seek has run.
    public func columnWidthDidSettle() {
        guard let held = widthChangeAnchor else { return }
        widthChangeSettled = true
        pendingScrollAnchor = held
    }

    /// The reading column was measured at a new width (rotation, a resized
    /// window, the sidebar): the same re-anchor, for every width change. The
    /// first measurement (`old` of 0) is a layout, not a change.
    public func columnWidthDidChange(from old: CGFloat, to new: CGFloat) {
        guard old > 0, new > 0, abs(new - old) >= 0.5 else { return }
        columnWidthWillChange()
    }

    /// Handles a tap on the reading surface at `x` in a column of `width`.
    ///
    /// The rule itself is ``ReaderTapAction``; this is only where it is applied,
    /// so the rule stays gradeable without a rendered column. Wrap the call in
    /// `withAnimation(ReaderMotion.chrome(reduceMotion:))` from the view.
    ///
    /// - Returns: what the tap did, so a caller can animate the right thing.
    @discardableResult
    public func handleReadingSurfaceTap(atX x: CGFloat, columnWidth: CGFloat) -> ReaderTapAction {
        let action = ReaderTapAction.action(
            for: ReaderTapZone.zone(atX: x, width: columnWidth),
            chromeHidden: isFocusModeActive
        )
        switch action {
        case .toggleChrome:  toggleFocusMode()
        case .toggleToolbar: toggleToolbar()
        }
        return action
    }

    // MARK: - Citation jump

    /// Carries the reader to the block a citation named, and arms the wash that
    /// will tell them where they landed.
    ///
    /// The move goes through ``pendingScrollAnchor``, the same one currency
    /// every seek in this reader speaks, so a citation jump is carried, clamped
    /// and *measured* exactly like the chapter scrubber and the jump-to-note. It
    /// deliberately publishes no position of its own: the wash is armed from the
    /// measured landing in ``reportVisibleTopBlock(_:)``, never from this ask.
    ///
    /// ## What calls it, exactly
    ///
    /// One production caller: a citation chip tapped in the Ask the reader
    /// presented (AppFeature `ReadingFlowModel.followCitation`). Citations are
    /// chapter numbers parsed from the answer's text (`AskCitations`); the
    /// deployed stream carries no citation and no passage. So a block exists only
    /// when the chip names the chapter on screen **and** Ask was opened from a
    /// passage's "Ask about this" **and** that passage resolves to exactly one
    /// block (``ReaderCitationResolver``, OD-10). Then this is called and the
    /// wash follows the measured landing. Every other chip is chapter-level: a
    /// chip for another chapter opens it in the same reader with no wash, and a
    /// chip for this chapter without a resolvable passage leaves the reader where
    /// it is, with no wash and no claim about a passage. Book Detail's Ask chips
    /// open the reader at chapter level and never call this.
    ///
    /// Paginated reading carries the same live wash source
    /// (``ReaderPageContent``) under the same measured-landing rule. There a
    /// jump turns to the page holding the block, and the position a page
    /// measures is its first block, so the wash paints only when the cited block
    /// is within ``ReaderCitationJump/paragraphTolerance`` of the top of the page
    /// the reader lands on; deeper into a page the page still turns, and nothing
    /// is washed.
    ///
    /// - Parameter blockIndex: the cited block. Clamped into the chapter;
    ///   ignored entirely when the chapter has no blocks.
    public func jumpToCitation(blockIndex: Int) {
        guard !blocks.isEmpty else { return }
        let clamped = max(0, min(blockIndex, blocks.count - 1))
        citationRequest.request(target: clamped, measuredBlockIndex: currentTopBlockIndex)
        publishCitationWash()
        pendingScrollAnchor = clamped
    }

    /// Takes the citation wash off after ``ReaderCitationJump/washDuration``.
    /// Called by the view that timed it — nothing here runs a clock.
    public func clearCitationWash() {
        citationRequest.clearWash()
        publishCitationWash()
    }

    /// Closes any open citation jump and removes any wash — for a reader who has
    /// left the chapter the citation pointed into.
    public func abandonCitationJump() {
        citationRequest.abandon()
        publishCitationWash()
    }

    /// Copies the request's visible half onto the observable surface — and only
    /// when it has actually moved.
    ///
    /// **An assignment, deliberately, and never an in-place mutation.** That is
    /// the distinction `READER-WASH-WEDGE` turned on, and it was measured rather
    /// than assumed (Swift 6, macOS 26 host): the `@Observable` macro's generated
    /// `_modify` accessor notifies observers around **every** in-place mutation
    /// without comparing anything, while its `set` accessor does not notify when
    /// an `Equatable` value is assigned unchanged. `citationRequest.observe(...)`
    /// is a `mutating` call — an `_modify` — so held on the observable surface it
    /// republished on every block the reader crossed, including the calls that
    /// return at their first `guard` because no jump is open.
    ///
    /// The guard below is therefore belt-and-braces rather than the load-bearing
    /// part: with ``ReaderCitationJump/Wash`` `Equatable`, the framework already
    /// declines to notify on an unchanged assignment. It is kept because it makes
    /// the invariant local and true independently of both of those facts — a
    /// `Wash` that stopped being `Equatable` would otherwise start republishing
    /// silently. What actually holds the invariant is
    /// `ReaderColumnObservationTests`, which asks the framework what the column's
    /// body registered rather than trusting either rule.
    private func publishCitationWash() {
        let wash = citationRequest.wash
        guard wash != citationWash else { return }
        citationWash = wash
    }

    // MARK: - Depth / tone labels

    /// The available depth variants filtered to those present in the chapter
    /// and belonging to the known variant family. Unknown cases are hidden.
    public var availableVariants: [VariantKey] {
        variantFamily.variantKeys.filter { chapter.availableVariants.contains($0) }
    }

    /// Human-readable display label for a depth variant.
    public func displayName(for variant: VariantKey) -> String {
        variant.displayName
    }

    /// Human-readable display label for a tone.
    public func displayName(for tone: ToneKey) -> String {
        switch tone {
        case .gentle:      return "Gentle"
        case .direct:      return "Direct"
        case .competitive: return "Competitive"
        case .unknown:     return ""
        }
    }

    // MARK: - Private helpers

    private func rebuildContent(preservingTopIndex topIndex: Int) {
        let resolved = resolver.resolve(
            chapter: chapter,
            selectedVariant: selectedVariant,
            selectedTone: selectedTone
        )
        let newBlocks = builder.build(from: resolved)
        resolvedChapter = resolved
        blocks = newBlocks
        pagination = ReaderPagination(blocks: newBlocks)
        // The rebuilt content can be shorter than what the reader was reading.
        // Clamping is a correction to a position that already exists, not a new
        // measurement — the anchor below is what re-measures it once the new
        // blocks are on screen.
        currentTopBlockIndex = max(0, min(currentTopBlockIndex, newBlocks.count - 1))
        pendingScrollAnchor = max(0, min(topIndex, newBlocks.count - 1))
    }

    /// Read-modify-write of this book's record: the reader owns depth and tone
    /// only, so every other stored field (the learning mode and audio default
    /// Book Detail's sheet once wrote) survives a reader save (CL-053).
    private func persistPreferences() {
        guard let ticket = try? workPermit.begin() else { return }
        let key = BookReadingPreferences.storageKey(for: bookId)
        let variant = selectedVariant.rawValue
        let tone = selectedTone.rawValue
        try? workPermit.commit(ticket) {
            var prefs = store.value(BookReadingPreferences.self, forKey: key)
                ?? BookReadingPreferences(variantKeyRaw: variant, toneKeyRaw: tone)
            prefs.variantKeyRaw = variant
            prefs.toneKeyRaw = tone
            try store.set(prefs, forKey: key)
        }
    }
}

// MARK: - VariantKey / ToneKey helpers

private extension VariantKey {
    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

private extension ToneKey {
    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}
