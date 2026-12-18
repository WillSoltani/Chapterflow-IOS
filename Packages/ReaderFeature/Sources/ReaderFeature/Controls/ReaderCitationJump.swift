import Foundation

/// The state of "take me to the passage this answer cited", from the tap on the
/// citation to the wash fading off the block the reader actually landed on.
///
/// ## Why the wash follows the landing and not the request
///
/// Every seek in this reader is a *request*: `pendingScrollAnchor` names a
/// block, the column tries to carry the reader there, and the position that
/// results is measured from the rendered frames — never from the ask. That is
/// `READER-SEEK-DEAD`'s lesson, and it applies twice over to a highlight wash,
/// whose entire job is to tell the reader **where they landed**. A wash painted
/// on the requested block would be the app pointing confidently at a paragraph
/// the reader is not looking at.
///
/// So when a jump *carries* the reader, this type does not wash anything on
/// request. It holds the request open, watches the measured positions the column
/// reports, and arms the wash on the **measured** block — and only when that
/// block is within ``paragraphTolerance`` of the one that was cited. A landing
/// further away than that is not the cited passage, and the honest response is
/// no wash at all: the reader has still been moved, and nothing claims
/// otherwise.
///
/// The one case that does not go through a landing is the one where there is no
/// carrying to measure: the cited passage is already within a paragraph of the
/// reading line. ``request(target:measuredBlockIndex:)`` arms on the cited block
/// there and closes the request, because the column may never report a crossing
/// and a request waiting for a landing that is not coming would expire silently.
///
/// ## The bound
///
/// A request cannot stay open forever waiting for a landing that will never
/// come — a clamped seek, a chapter rebuilt under it, a reader who starts
/// scrolling by hand. ``reportBudget`` measured positions is the bound, and it
/// is measured in *reports* rather than seconds so it is exact on any machine
/// and needs no clock. Cross it and the request is abandoned, closed, and
/// silent.
public struct ReaderCitationJump: Equatable, Sendable {

    /// How far from the cited block a landing may be and still be "there".
    ///
    /// One block. The product promise is *within one paragraph of the target*,
    /// and a block is the unit this reader measures positions in — the
    /// paragraph, bullet or card the column has brought to its reading line.
    public static let paragraphTolerance = 1

    /// How many measured positions a request waits through before it is
    /// abandoned.
    ///
    /// Eight. A seek reports each block it crosses, so a jump that overshoots by
    /// a few blocks and settles back still lands inside this; a jump whose
    /// target the column cannot reach at all is closed within a few blocks of
    /// hand-scrolling rather than washing a block minutes later.
    public static let reportBudget = 8

    /// How long the wash stays before it fades — DESIGN_LANGUAGE_SPEC §Reader,
    /// *"a 2s accent-tinted highlight wash that fades"*.
    ///
    /// Held here rather than in the view so the number the product ships is the
    /// number a test can read. The *waiting* is the view's job (a `.task(id:)`
    /// bound to the armed token), so nothing in this model runs a timer.
    public static let washDuration: Duration = .seconds(2)

    /// The cited block a request is still waiting to land on, or `nil` when no
    /// request is open.
    public private(set) var target: Int?

    /// Measured positions this request will still wait through.
    public private(set) var reportsRemaining = 0

    /// The block the wash is currently painted on, or `nil` for no wash.
    public private(set) var washedBlockIndex: Int?

    /// Increments each time a wash is armed.
    ///
    /// The view's fade-out is `.task(id: washToken)`, so re-jumping to the block
    /// already washed restarts the two seconds instead of inheriting the tail of
    /// the previous one — which is what a plain `Int?` identity would do.
    public private(set) var washToken = 0

    /// Whether a wash is on screen.
    public var isWashing: Bool { wash.isWashing }

    /// The accessibility identifier the reading column carries while this is the
    /// state.
    public var columnAccessibilityIdentifier: String { wash.columnAccessibilityIdentifier }

    /// The part of this state a reader can **see**, and the only part the view
    /// layer is given.
    ///
    /// ## Why it is split out at all
    ///
    /// ``target`` and ``reportsRemaining`` move on **every measured position the
    /// reader crosses** — ``observe(measuredBlockIndex:)`` is called once per
    /// block, for as long as somebody is reading — while ``washedBlockIndex``
    /// moves at most twice per citation jump, and only when a reader-presented
    /// Ask's chip resolves to a passage (see
    /// ``ReaderControlsModel/jumpToCitation(blockIndex:)``).
    ///
    /// Held as one value on the reader's `@Observable` model, that difference
    /// disappears. A `mutating` call goes through the macro's generated `_modify`
    /// accessor, which notifies observers around the mutation **without comparing
    /// anything** — so a budget decrement, or a call that returns at its first
    /// `guard` because no request is open, invalidates every view that read the
    /// whole value. The reading column was one of those views, it is deliberately
    /// non-lazy, and rebuilding it once per block crossed is precisely the cost
    /// `WP-READER-STALL-01` measured and removed (`READER-WASH-WEDGE`,
    /// docs/PerfBudget.md).
    ///
    /// So the model keeps the request outside the observable surface and
    /// publishes **this** — small, `Equatable`, and written only when it actually
    /// changes.
    public struct Wash: Equatable, Sendable {

        /// No wash, and no jump has ever armed one.
        public static let none = Wash(blockIndex: nil, token: 0)

        /// The block the wash is painted on, or `nil` for no wash.
        public let blockIndex: Int?

        /// Increments each time a wash is armed — see ``ReaderCitationJump/washToken``.
        public let token: Int

        /// Whether a wash is on screen.
        public var isWashing: Bool { blockIndex != nil }

        /// The accessibility identifier the reading column carries while this is
        /// the state — the wash's state, said on the view rather than only in a
        /// value type.
        ///
        /// Deliberately on the *column* rather than on the washed block: the
        /// block's own identifier is how `JourneyRobot.placement(of:)` finds a
        /// chapter block by its text, and overwriting it would break the
        /// position journeys to decorate a highlight.
        ///
        /// **No UI lane asserts it, and it is not known that one could.** It is
        /// applied by ``ReaderCitationWashState`` to a view that is deliberately
        /// not an accessibility element — the reasoning is there — and no journey
        /// drives a wash: the one path that opens a citation jump needs a streamed
        /// Ask answer citing the chapter on screen, after a passage Ask
        /// (``ReaderControlsModel/jumpToCitation(blockIndex:)``). What is graded
        /// here is that the state has two distinct names; that is all this string
        /// currently earns.
        public var columnAccessibilityIdentifier: String {
            isWashing ? "reader.column.wash.on" : "reader.column.wash.off"
        }
    }

    /// This state's visible half. See ``Wash``.
    public var wash: Wash { Wash(blockIndex: washedBlockIndex, token: washToken) }

    /// Opens a request for `target`, given where the reader is measured to be
    /// right now.
    ///
    /// When the reader is *already* within tolerance of the cited block the wash
    /// is armed immediately and no request is left open: the column has at most
    /// a paragraph to carry, so the position rule may never report a crossing,
    /// and a request waiting for a landing that is not coming would expire
    /// silently and wash nothing.
    ///
    /// It arms on the **cited** block here, not on the measured one, and that is
    /// not a contradiction of the rule above. ``observe(measuredBlockIndex:)``
    /// washes the measured block because the reader was *carried* and where they
    /// came to rest is the only honest answer. Here they were not carried: the
    /// cited passage is within a paragraph of the reading line, on screen, and
    /// it is the thing the citation is pointing at.
    public mutating func request(target: Int, measuredBlockIndex: Int) {
        if abs(measuredBlockIndex - target) <= Self.paragraphTolerance {
            arm(on: target)
            self.target = nil
            reportsRemaining = 0
            return
        }
        self.target = target
        reportsRemaining = Self.reportBudget
        washedBlockIndex = nil
    }

    /// Feeds one measured position to an open request.
    ///
    /// Arms the wash when the reader has landed within tolerance of the cited
    /// block, abandons the request when the budget runs out, and does nothing
    /// at all when no request is open.
    public mutating func observe(measuredBlockIndex: Int) {
        guard let target else { return }
        if abs(measuredBlockIndex - target) <= Self.paragraphTolerance {
            arm(on: measuredBlockIndex)
            self.target = nil
            reportsRemaining = 0
            return
        }
        reportsRemaining -= 1
        if reportsRemaining <= 0 {
            self.target = nil
        }
    }

    /// Takes the wash off, after its two seconds. Idempotent.
    public mutating func clearWash() {
        washedBlockIndex = nil
    }

    /// Closes any open request without washing anything — for a reader who has
    /// left the chapter the citation pointed into.
    public mutating func abandon() {
        target = nil
        reportsRemaining = 0
        washedBlockIndex = nil
    }

    private mutating func arm(on blockIndex: Int) {
        washedBlockIndex = blockIndex
        washToken &+= 1
    }
}
