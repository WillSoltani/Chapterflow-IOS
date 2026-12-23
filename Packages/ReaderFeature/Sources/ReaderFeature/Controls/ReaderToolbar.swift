import SwiftUI
import Models
import DesignSystem
import Persistence

/// The auto-hiding reader control bar overlaid at the bottom of the reading surface.
///
/// Contains the depth (variant) and tone switchers, a reading-mode toggle,
/// quick access to the appearance panel, and a focus-mode button.
/// Also hosts the "Recommended for you" depth hint slot (filled by P6.4).
///
/// Depth and tone switches update content instantly via `ReaderControlsModel`
/// — no network call is made.
public struct ReaderToolbar: View {
    private let model: ReaderControlsModel
    private let navModel: ChapterNavModel?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(
        model: ReaderControlsModel,
        navModel: ChapterNavModel? = nil
    ) {
        self.model = model
        self.navModel = navModel
    }

    /// The block a depth or tone switch has to preserve, read **at the moment
    /// the switch is tapped**.
    ///
    /// Deliberately not an `Int` passed in from the reading surface. That made
    /// the surface's own `body` read `currentTopBlockIndex`, so every measured
    /// position report — one per block crossed during a drag — invalidated
    /// `ReaderControlSurface` and rebuilt the whole reading column under the
    /// moving finger. Read inside the button's action instead, it is not a body
    /// dependency at all, and it is the block the reader is on when they tap
    /// rather than the one they were on when the toolbar was last built.
    ///
    /// Measured (WP-READER-STALL-01, docs/PerfBudget.md): with this and the
    /// header split below in place, the column's body is built **once** for a
    /// whole reading session instead of once per block crossed. That is real
    /// waste removed — and it was measured **not** to be what
    /// `READER-SCROLL-STALL` was; the stall survived it and was fixed elsewhere.
    private var topIndexAtTapTime: Int { model.currentTopBlockIndex }

    /// The depth and tone chips' minimum height: the 44 pt touch target
    /// (AGENTS §14, NL-codex-reconcile-14). They were 36 pt, which the
    /// accessibility matrix measured and routed as `undersized-target`.
    static let chipMinHeight: CGFloat = 44

    public var body: some View {
        VStack(spacing: 0) {
            recommendedHint
            mainControls
        }
        .background(
            RoundedRectangle(cornerRadius: .cfRadius16)
                .fill(reduceTransparency
                    ? AnyShapeStyle(Color.cfSecondaryBackground)
                    : AnyShapeStyle(.regularMaterial))
        )
        .shadow(color: .black.opacity(0.08), radius: 12, x: 0, y: -2)
        .padding(.horizontal, .cfSpacing16)
        .padding(.bottom, .cfSpacing8)
        .dynamicTypeSize(...ReaderFloatingChrome.largestTextSize)
    }

    // MARK: - Recommended depth hint (P6.4)

    @ViewBuilder
    private var recommendedHint: some View {
        if let recommended = model.recommendedVariant,
           recommended != model.selectedVariant,
           !recommended.isUnknown {
            VStack(spacing: 0) {
                Button {
                    model.switchVariant(recommended, currentTopIndex: topIndexAtTapTime)
                } label: {
                    HStack(alignment: .top, spacing: .cfSpacing8) {
                        Image(systemName: "sparkles")
                            .font(.cfCaption)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Recommended for you: \(model.displayName(for: recommended))")
                                .font(.cfCaption)
                                .fontWeight(.medium)
                            if let rationale = model.recommendedRationale, !rationale.isEmpty {
                                Text(rationale)
                                    .font(.cfCaption2)
                                    .foregroundStyle(Color.cfAccent.opacity(0.8))
                            }
                        }
                    }
                    .foregroundStyle(Color.cfAccent)
                    .padding(.horizontal, .cfSpacing16)
                    .padding(.vertical, .cfSpacing8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    "Switch to recommended depth: \(model.displayName(for: recommended))"
                )

                Divider().padding(.horizontal, .cfSpacing12)
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    // MARK: - Main controls

    private var mainControls: some View {
        VStack(spacing: 0) {
            scrubberRow
            Divider().padding(.horizontal, .cfSpacing12)
            if !model.availableVariants.isEmpty {
                depthRow
                Divider().padding(.horizontal, .cfSpacing12)
            }
            toneRow
            Divider().padding(.horizontal, .cfSpacing12)
            actionRow
            if navModel != nil {
                Divider().padding(.horizontal, .cfSpacing12)
                navRow
            }
        }
    }

    // MARK: - Scrubber row

    private var scrubberRow: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            sectionLabel("Position")
            ChapterScrubberView(
                readPercent: model.readPercent,
                blockCount: model.blocks.count
            ) { [model] blockIndex in
                model.pendingScrollAnchor = blockIndex
            }
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.top, .cfSpacing12)
        .padding(.bottom, .cfSpacing8)
    }

    // MARK: - Nav row (prev / ToC / next)

    @ViewBuilder
    private var navRow: some View {
        if let nav = navModel {
            HStack {
                previousButton(nav: nav)
                Spacer()
                tocButton(nav: nav)
                Spacer()
                nextButton(nav: nav)
            }
            .padding(.horizontal, .cfSpacing16)
            .padding(.vertical, .cfSpacing8)
        }
    }

    private func previousButton(nav: ChapterNavModel) -> some View {
        Button {
            nav.goToPreviousChapter()
        } label: {
            HStack(spacing: .cfSpacing4) {
                Image(systemName: "chevron.left")
                    .font(.cfCaption.weight(.semibold))
                Text("Previous")
                    .font(.cfCaption)
            }
            .foregroundStyle(nav.canGoPrevious ? Color.cfLabel : Color.cfTertiaryLabel)
            .padding(.horizontal, .cfSpacing12)
            .padding(.vertical, .cfSpacing8)
            .cfTapTarget()
            .background(Color.cfSecondaryFill, in: RoundedRectangle(cornerRadius: .cfRadius8))
        }
        .buttonStyle(.plain)
        .disabled(!nav.canGoPrevious)
        .accessibilityLabel("Previous chapter")
        .accessibilityHint(nav.canGoPrevious ? "" : "No previous chapter available")
    }

    /// The reader's Contents control — a **toggle**, not an opener.
    ///
    /// On iPhone the contents are a sheet and the sheet's own Done button
    /// writes the `false`, so an open-only control was survivable. At regular
    /// width they are a sidebar with no Done button and no dismiss gesture
    /// (`TableOfContentsView`, `isSheet: false`), so `isToCPresented = true`
    /// left an iPad reader with no way to get the contents off the screen and
    /// their reading column 300 pt narrower for the rest of the session.
    /// Toggling is also what the control already looked like it did.
    private func tocButton(nav: ChapterNavModel) -> some View {
        Button {
            nav.toggleTableOfContents()
        } label: {
            HStack(spacing: .cfSpacing4) {
                Image(systemName: "list.bullet")
                    .font(.cfCaption)
                Text("Contents")
                    .font(.cfCaption)
            }
            .foregroundStyle(Color.cfAccent)
            .padding(.horizontal, .cfSpacing12)
            .padding(.vertical, .cfSpacing8)
            .cfTapTarget()
            .background(Color.cfAccent.opacity(0.1), in: RoundedRectangle(cornerRadius: .cfRadius8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Table of Contents")
        // The control's state, said out loud: VoiceOver announces the contents
        // as selected while they are showing, so the toggle is not a silent one.
        .accessibilityAddTraits(nav.isToCPresented ? .isSelected : [])
    }

    private func nextButton(nav: ChapterNavModel) -> some View {
        Button {
            nav.goToNextChapter()
        } label: {
            HStack(spacing: .cfSpacing4) {
                Text("Next")
                    .font(.cfCaption)
                Image(systemName: "chevron.right")
                    .font(.cfCaption.weight(.semibold))
            }
            .foregroundStyle(nav.canGoNext ? Color.cfLabel : Color.cfTertiaryLabel)
            .padding(.horizontal, .cfSpacing12)
            .padding(.vertical, .cfSpacing8)
            .cfTapTarget()
            .background(Color.cfSecondaryFill, in: RoundedRectangle(cornerRadius: .cfRadius8))
        }
        .buttonStyle(.plain)
        .disabled(!nav.canGoNext)
        .accessibilityLabel("Next chapter")
        .accessibilityHint(nav.canGoNext ? "" : "Next chapter is locked or unavailable")
    }

    // MARK: - Depth row

    private var depthRow: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            sectionLabel("Depth")
            HStack(spacing: .cfSpacing4) {
                ForEach(model.availableVariants, id: \.rawValue) { variant in
                    depthButton(for: variant)
                }
            }
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.top, .cfSpacing12)
        .padding(.bottom, .cfSpacing12)
    }

    private func depthButton(for variant: VariantKey) -> some View {
        let isSelected = model.selectedVariant == variant
        let isRecommended = model.recommendedVariant == variant && !variant.isUnknown
        let bgColor: Color = isSelected
            ? Color.cfAccent
            : (isRecommended ? Color.cfAccent.opacity(0.1) : Color.cfSecondaryFill)

        return Button {
            model.switchVariant(variant, currentTopIndex: topIndexAtTapTime)
        } label: {
            HStack(spacing: 3) {
                if isRecommended {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.cfAccent)
                }
                Text(model.displayName(for: variant))
                    .font(.cfSubheadline)
                    .foregroundStyle(isSelected ? Color.white : Color.cfLabel)
            }
            .frame(maxWidth: .infinity, minHeight: Self.chipMinHeight)
            .background(
                RoundedRectangle(cornerRadius: .cfRadius8)
                    .fill(bgColor)
                    .animation(reduceMotion ? .none : .spring(duration: 0.2), value: isSelected)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(model.displayName(for: variant)) depth\(isRecommended ? ", recommended for you" : "")"
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Tone row

    private var toneRow: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            sectionLabel("Tone")
            HStack(spacing: .cfSpacing4) {
                ForEach([ToneKey.gentle, .direct, .competitive], id: \.rawValue) { tone in
                    toneButton(for: tone)
                }
            }
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.top, .cfSpacing12)
        .padding(.bottom, .cfSpacing12)
    }

    private func toneButton(for tone: ToneKey) -> some View {
        let isSelected = model.selectedTone == tone
        return Button {
            model.switchTone(tone, currentTopIndex: topIndexAtTapTime)
        } label: {
            Text(model.displayName(for: tone))
                .font(.cfSubheadline)
                .foregroundStyle(isSelected ? Color.white : Color.cfLabel)
                .frame(maxWidth: .infinity, minHeight: Self.chipMinHeight)
                .background(
                    RoundedRectangle(cornerRadius: .cfRadius8)
                        .fill(isSelected ? Color.cfAccent : Color.cfSecondaryFill)
                        .animation(reduceMotion ? .none : .spring(duration: 0.2), value: isSelected)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(model.displayName(for: tone)) tone")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Action row

    private var actionRow: some View {
        HStack {
            readingModeButton
            Spacer()
            // Drawn only when the host can present the book's preferences (CL-081).
            if model.offersBookPreferences {
                bookPreferencesButton
                Spacer().frame(width: .cfSpacing16)
            }
            appearanceButton
            Spacer().frame(width: .cfSpacing16)
            focusModeButton
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing8)
    }

    private var readingModeButton: some View {
        Button {
            withAnimation(reduceMotion ? .none : .spring(duration: 0.25)) {
                switch model.readingMode {
                case .scroll:   model.readingMode = .paginate
                case .paginate: model.readingMode = .scroll
                }
            }
        } label: {
            HStack(spacing: .cfSpacing4) {
                Image(systemName: model.readingMode == .scroll
                    ? "doc.text.below.ecg"
                    : "doc.text")
                    .font(.cfCallout)
                Text(model.readingMode == .scroll ? "Scroll" : "Pages")
                    .font(.cfCaption)
            }
            .foregroundStyle(Color.cfLabel)
            .padding(.horizontal, .cfSpacing12)
            .padding(.vertical, .cfSpacing8)
            .background(Color.cfSecondaryFill, in: RoundedRectangle(cornerRadius: .cfRadius8))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            model.readingMode == .scroll
                ? "Switch to paginated reading"
                : "Switch to scroll reading"
        )
    }

    private var appearanceButton: some View {
        Button {
            model.isAppearancePanelPresented = true
        } label: {
            Image(systemName: "textformat.size")
                .font(.cfCallout)
                .foregroundStyle(Color.cfLabel)
                .frame(width: 44, height: 44)
                .background(Color.cfSecondaryFill, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reading appearance")
    }

    private var bookPreferencesButton: some View {
        Button {
            model.isBookPreferencesPanelPresented = true
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.cfCallout)
                .foregroundStyle(Color.cfLabel)
                .frame(width: 44, height: 44)
                .background(Color.cfSecondaryFill, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Book reading preferences")
    }

    private var focusModeButton: some View {
        Button {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .easeInOut(duration: 0.3)) {
                model.toggleFocusMode()
            }
        } label: {
            Image(systemName: model.isFocusModeActive ? "eye.slash" : "eye")
                .font(.cfCallout)
                .foregroundStyle(model.isFocusModeActive ? Color.cfAccent : Color.cfLabel)
                .frame(width: 44, height: 44)
                .background(
                    Circle()
                        .fill(
                            model.isFocusModeActive
                                ? Color.cfAccent.opacity(0.12)
                                : Color.cfSecondaryFill
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            model.isFocusModeActive ? "Exit focus mode" : "Enter focus mode"
        )
    }

    // MARK: - Helpers

    @ViewBuilder
    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.cfCaption)
            .foregroundStyle(Color.cfSecondaryLabel)
    }
}

// MARK: - VariantKey helper

private extension VariantKey {
    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}
