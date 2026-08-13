import SwiftUI
import Testing
import DesignSystem

/// WP-L10N-02 deliverable 3 — pseudo-locale **length** under a large Dynamic
/// Type size, measured rather than asserted.
///
/// The OS pseudolanguage run (`scripts/l10n-pseudo-run.sh en-XA`) produced **no
/// signal**: no catalog in this repository compiles to a strings table, so
/// `en-XA` accents nothing and the length half of the check never happened
/// (`docs/LOCALIZATION.md` §7). That is a real, still-open defect — but it is
/// not a reason to ship an unmeasured layout claim.
///
/// This suite closes the length half without a strings table, using the
/// repository's own bundle-free transform: ``PseudoLocalization/transform(_:style:)``
/// expands a string by ~40 % (`en-XA`) or ~100 % + RTL isolates (`ar-XB`), and
/// ``LayoutProbe`` measures what SwiftUI's layout engine does with the result at
/// `DynamicTypeSize.accessibility5`. Length and size together, which is what
/// breaks layouts.
///
/// **What it asserts.** Every surface whose *visible* copy this package changed
/// is registered with the literal it ships and the literal it replaced at
/// `d9f92d0`. Then:
///
/// - copy whose rendering is unchanged must be *proved* unchanged, character for
///   character — no layout claim is needed for text the reader already sees;
/// - copy whose rendering changed is measured expanded, at an accessibility type
///   size, at the narrowest shipped width, and must stay within a recorded
///   growth allowance;
/// - a wrapping surface must not carry a clipping modifier, so expansion wraps
///   instead of truncating to meaninglessness.
///
/// **What it cannot assert.** Absolute fit inside a Lock Screen widget accessory
/// family: those container sizes are set by WidgetKit on a real device and are
/// UNEVALUABLE on this lane (D2-RUNTIME-ENVIRONMENT). For those surfaces the
/// claim is bounded to non-regression — expanded, this package's copy needs no
/// more width than the copy that already shipped there.
@Suite("Localization layout guard", .timeLimit(.minutes(2)))
@MainActor
struct LocalizationLayoutGuardTests {

    // MARK: - L0: the probe must actually respond to length and to type size

    /// The failure this suite exists to prevent is a check that measures
    /// nothing and reports success — exactly what `en-XA` did. So before any
    /// surface is judged, prove the two variables the deliverable names are
    /// both live in this harness: more text must cost more height, and a larger
    /// Dynamic Type size must cost more height.
    @Test("the probe responds to expansion and to text size")
    func probeRespondsToLengthAndTextSize() throws {
        let short = "This device still holds 88 grades that could not be sent."
        let expanded = PseudoLocalization.transform(short, style: .accented)
        #expect(expanded.count > short.count, "the pseudo transform did not expand the string")

        let width: CGFloat = 200
        let font = LocalizationTypeScale.footnote.font(at: 13)
        let plain = try LayoutProbe.height(of: short, font: font, width: width)
        let longer = try LayoutProbe.height(of: expanded, font: font, width: width)
        #expect(
            longer > plain,
            "expansion did not change measured height (\(plain) → \(longer)); the length half is not being measured"
        )

        let big = try LayoutProbe.height(
            of: short, font: LocalizationTypeScale.footnote.font(at: 44), width: width
        )
        #expect(
            big > plain,
            "an accessibility point size did not change measured height (\(plain) → \(big)); the text-size half is not being measured"
        )

        let icon = try LayoutProbe.iconWidth("archivebox", font: LocalizationTypeScale.body.font(at: 53))
        #expect(
            icon > 1 && icon < 300,
            "leading-icon width measured as \(icon) pt, which is not a plausible symbol width; badge text widths derived from it would be fiction"
        )
    }

    /// Why this suite states size in points rather than in `DynamicTypeSize`.
    ///
    /// macOS does not implement Dynamic Type, so the environment value that an
    /// iOS host would honour changes nothing here. That is recorded as an
    /// executable fact rather than a comment: the day this host starts honouring
    /// it, this test fails and the suite should switch to the environment path,
    /// which is closer to what ships.
    @Test("DynamicTypeSize is inert on this host, which is why sizes are stated in points")
    func dynamicTypeSizeIsInertOnThisHost() throws {
        let sample = "This device still holds 88 grades that could not be sent."
        let font = LocalizationTypeScale.footnote.font(at: 13)
        let atLarge = try LayoutProbe.environmentHeight(
            of: sample, font: font, width: 200, typeSize: .large
        )
        let atAccessibility5 = try LayoutProbe.environmentHeight(
            of: sample, font: font, width: 200, typeSize: .accessibility5
        )
        #expect(
            atLarge == atAccessibility5,
            "this host now honours DynamicTypeSize (\(atLarge) → \(atAccessibility5)); switch LocalizationTypeScale to the environment path and re-measure every allowance"
        )
    }

    // MARK: - L1: the register must describe the app as it is

    @Test("every registered literal is present in the file it claims to ship in")
    func registerMatchesSource() throws {
        for surface in LocalizationLayoutRegister.all {
            let url = try LocalizationLayoutRegister.repositoryRoot().appendingPathComponent(surface.file)
            let contents = try String(contentsOf: url, encoding: .utf8)
            #expect(
                contents.contains(surface.shipped),
                """
                \(surface.id): the registered shipped literal is not in \(surface.file).
                The copy changed without the layout measurement being redone. Re-measure and \
                update the register, or restore the copy.
                Expected: \(surface.shipped)
                """
            )
        }
    }

    // MARK: - L2: unchanged copy must be provably unchanged

    /// A surface whose rendered characters are identical to the base revision
    /// raises no layout question at all — but only if that identity is proved
    /// rather than asserted. `^[…](inflect: true)` and a hand-branched ternary
    /// are compared through the same reducer, so this is a real comparison of
    /// what the reader sees.
    @Test("copy this package rewrote but did not lengthen renders identically")
    func unchangedCopyRendersIdentically() throws {
        for surface in LocalizationLayoutRegister.unchanged {
            let shipped = surface.renderedShipped
            let replaced = surface.renderedReplaced
            #expect(
                shipped == replaced,
                """
                \(surface.id) was registered as unchanged but does not render identically.
                Move it to `lengthChanged` and measure it, or fix the copy.
                shipped:  \(shipped)
                replaced: \(replaced)
                """
            )
        }
    }

    // MARK: - L3: lengthened copy, expanded, at an accessibility type size

    @Test("lengthened copy stays within its recorded growth allowance")
    func lengthenedCopyStaysWithinAllowance() throws {
        for surface in LocalizationLayoutRegister.lengthChanged {
            for (step, point) in surface.scale.measurementPoints.enumerated() {
                let font = surface.scale.font(at: point)
                for style in [PseudoLocalization.Style.accented, .bidi] {
                    let shipped = PseudoLocalization.transform(surface.renderedShipped, style: style)
                    let replaced = PseudoLocalization.transform(surface.renderedReplaced, style: style)
                    let measured: CGFloat
                    let baseline: CGFloat

                    switch surface.container {
                    case .wrapping(let width, let leadingIcon):
                        let textWidth = try surface.textWidth(
                            total: width, icon: leadingIcon, step: step
                        )
                        #expect(
                            textWidth > 80,
                            "\(surface.id): only \(textWidth) pt left for text at \(point) pt — the surface itself no longer fits its container"
                        )
                        measured = try LayoutProbe.height(of: shipped, font: font, width: textWidth)
                        baseline = try LayoutProbe.height(of: replaced, font: font, width: textWidth)
                    case .singleLine:
                        measured = try LayoutProbe.width(of: shipped, font: font)
                        baseline = try LayoutProbe.width(of: replaced, font: font)
                    case .notMeasured:
                        Issue.record("\(surface.id) changed length but declares no container to measure in")
                        continue
                    }

                    #expect(baseline > 0, "\(surface.id): baseline measured as zero, nothing was rendered")
                    let ratio = measured / baseline
                    // The lane records what it measured; a number in the docs
                    // that is not in this log did not come from a run.
                    print(
                        "L10N-LAYOUT \(surface.id) \(surface.scale.label) \(point)pt \(style) "
                            + "shipped=\(measured) replaced=\(baseline) ratio=\(ratio) "
                            + "allowance=\(surface.allowance)"
                    )
                    #expect(
                        ratio <= surface.allowance + 0.005,
                        """
                        \(surface.id) [\(style), \(point) pt] needs \(ratio) × the room of the copy \
                        it replaced (\(measured) pt vs \(baseline) pt), over its recorded allowance \
                        of \(surface.allowance).
                        Recorded reason: \(surface.reason)
                        Shorten the copy, or re-measure and raise the allowance with a written reason.
                        """
                    )
                }
            }
        }
    }

    // MARK: - L4: a wrapping surface must be free to wrap

    /// "Truncates to meaninglessness" is only possible where something clips.
    /// Every registered wrapping surface is checked at source for a clipping
    /// modifier applied to the changed `Text`, so expansion can only cost
    /// height — which these surfaces have, being inside a `ScrollView`.
    @Test("wrapping surfaces carry no clipping modifier")
    func wrappingSurfacesDoNotClip() throws {
        let clippers = ["lineLimit(", "minimumScaleFactor(", "truncationMode("]
        for surface in LocalizationLayoutRegister.all {
            guard case .wrapping = surface.container else { continue }
            let url = try LocalizationLayoutRegister.repositoryRoot().appendingPathComponent(surface.file)
            let contents = try String(contentsOf: url, encoding: .utf8)
            guard let range = contents.range(of: surface.shipped) else {
                Issue.record("\(surface.id): literal not found; L1 explains why")
                continue
            }
            let tail = contents[range.upperBound...].prefix(320)
            let modifiers = tail.prefix(while: { $0 != "\u{7D}" })
            for clipper in clippers {
                #expect(
                    !modifiers.contains(clipper),
                    """
                    \(surface.id) is registered as a wrapping surface but its `Text` carries \
                    `.\(clipper))`. Expanded copy would truncate here rather than wrap. Either \
                    remove the modifier or re-register the surface as `.singleLine` and measure \
                    its width.
                    """
                )
            }
        }
    }
}
