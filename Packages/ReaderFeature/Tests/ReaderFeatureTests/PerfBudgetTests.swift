import Foundation
import Models
import Testing
@testable import ReaderFeature

// MARK: - Measured performance budgets (WP-PERF-01)
//
// Scenarios: reader open and chapter turn.
//
// Opening a chapter costs two distinguishable things. Decoding the payload is
// unavoidable and happens off the main actor. Resolving the chapter for the
// reader's depth/tone and building the block array is NOT off the main actor:
// `ReaderModel.performLoad` constructs `ReaderControlsModel` on the main actor,
// so that work sits directly between "bytes available" and "first rendered
// frame". A chapter turn pays it again; a depth or tone switch pays only the
// resolve+build, with no decode at all.
//
// The budget is therefore a ratio of main-actor pre-render work to the decode
// measured in the same process, so machine speed cancels out. The measured
// numbers are recorded in docs/PerfBudget.md.

@Suite("Performance budgets — reader open and chapter turn", .serialized)
struct ReaderPerfBudgetTests {

    @Test("main-actor pre-render work stays a fraction of the chapter decode")
    func preRenderWorkIsSmallRelativeToDecode() throws {
        let payload = makeLargeChapterJSON(
            keyTakeaways: 12,
            examples: 10,
            bullets: 24,
            prompts: 12
        )
        let chapter = try JSONDecoder.chapterFlow.decode(Chapter.self, from: payload)
        let resolver = ChapterContentResolver()
        let builder = ReaderContentBuilder()

        let decodeCost = ReaderPerfClock.median(iterations: 11) {
            _ = try? JSONDecoder.chapterFlow.decode(Chapter.self, from: payload)
        }

        let preRenderCost = ReaderPerfClock.median(iterations: 11) {
            let resolved = resolver.resolve(
                chapter: chapter,
                selectedVariant: .medium,
                selectedTone: .gentle
            )
            _ = builder.build(from: resolved)
        }

        let blocks = builder.build(from: resolver.resolve(
            chapter: chapter,
            selectedVariant: .medium,
            selectedTone: .gentle
        ))

        print(
            "PERF reader open — main-actor pre-render (\(payload.count / 1_024) KB chapter,"
                + " \(blocks.count) blocks)"
                + " | chapter JSON decode=\(ReaderPerfClock.format(decodeCost))"
                + " | resolve + build=\(ReaderPerfClock.format(preRenderCost))"
                + " | ratio=\(String(format: "%.3f", ReaderPerfClock.ratio(preRenderCost, decodeCost)))"
        )

        #expect(blocks.count > 40, "the fixture must be a realistically sized chapter")
        #expect(
            ReaderPerfClock.ratio(preRenderCost, decodeCost) <= 1.0,
            """
            Main-actor resolve+build cost \(ReaderPerfClock.format(preRenderCost)) against a \
            \(ReaderPerfClock.format(decodeCost)) decode. Work that blocks the first frame of a \
            chapter has overtaken the parse that produced it.
            """
        )
    }

    /// A depth switch re-resolves and rebuilds with no decode at all, and it
    /// happens while the reader is looking at the page. It must stay in the same
    /// cost class as the open path — never scale with anything else.
    @Test("a depth switch costs no more than the open path's resolve and build")
    func depthSwitchCostsNoMoreThanOpen() throws {
        let payload = makeLargeChapterJSON(keyTakeaways: 12, examples: 10, bullets: 24, prompts: 12)
        let chapter = try JSONDecoder.chapterFlow.decode(Chapter.self, from: payload)
        let resolver = ChapterContentResolver()
        let builder = ReaderContentBuilder()

        let openCost = ReaderPerfClock.median(iterations: 11) {
            _ = builder.build(from: resolver.resolve(
                chapter: chapter, selectedVariant: .medium, selectedTone: .gentle
            ))
        }
        let switchCost = ReaderPerfClock.median(iterations: 11) {
            _ = builder.build(from: resolver.resolve(
                chapter: chapter, selectedVariant: .hard, selectedTone: .direct
            ))
        }

        print(
            "PERF chapter turn / depth switch"
                + " | open resolve+build=\(ReaderPerfClock.format(openCost))"
                + " | switch resolve+build=\(ReaderPerfClock.format(switchCost))"
                + " | ratio=\(String(format: "%.3f", ReaderPerfClock.ratio(switchCost, openCost)))"
        )

        #expect(ReaderPerfClock.ratio(switchCost, openCost) <= 3.0)
    }
}

// MARK: - The catalog bound (CL-138)

/// The largest chapter the catalog renders, measured — not a guess. Method, in
/// docs/PerfBudget.md ("READER-SCROLL-STALL"): every chapter of the 140
/// `backend-ref/book-packages/*.v21.json` at `ef6f6a7ee`, adapted by the deployed
/// `validateBookPackage`, decoded as `Chapter`, and built through
/// `ChapterContentResolver` → `ReaderContentBuilder` for every available variant
/// and all three tones (1 903 chapters, 17 127 builds). Characters are every
/// string a built block carries, summed the same way as below.
extension ReaderPerfBudgetTests {

    static let catalogMaxBlocks = 35
    static let catalogMaxRenderedCharacters = 27_478

    /// Every character a block list carries, however deeply a block nests it.
    private static func renderedCharacters(_ value: Any) -> Int {
        if let string = value as? String { return string.count }
        return Mirror(reflecting: value).children.reduce(0) { $0 + renderedCharacters($1.value) }
    }

    @Test("the budget fixture is at least the catalog's largest chapter in blocks and text, and the pre-render budget holds on it")
    func budgetFixtureCoversTheCatalogMaximum() throws {
        // Sized to the measurement: in its SMALLEST variant/tone it is 139 blocks
        // and 28 471 characters, against the catalog's 35 and 27 478. The 93-block
        // fixture above covers the block count but not the text (18 439).
        let payload = makeLargeChapterJSON(keyTakeaways: 20, examples: 16, bullets: 40, prompts: 20)
        let chapter = try JSONDecoder.chapterFlow.decode(Chapter.self, from: payload)
        let resolver = ChapterContentResolver()
        let builder = ReaderContentBuilder()

        for variant in [VariantKey.easy, .medium, .hard] {
            for tone in [ToneKey.gentle, .direct, .competitive] {
                let blocks = builder.build(from: resolver.resolve(chapter: chapter, selectedVariant: variant, selectedTone: tone))
                #expect(blocks.count >= Self.catalogMaxBlocks, "\(variant.rawValue)/\(tone): fewer blocks than the catalog's largest chapter")
                #expect(
                    Self.renderedCharacters(blocks) >= Self.catalogMaxRenderedCharacters,
                    "\(variant.rawValue)/\(tone): less text than the catalog's largest chapter"
                )
            }
        }

        let decodeCost = ReaderPerfClock.median(iterations: 11) {
            _ = try? JSONDecoder.chapterFlow.decode(Chapter.self, from: payload)
        }
        let preRenderCost = ReaderPerfClock.median(iterations: 11) {
            _ = builder.build(from: resolver.resolve(chapter: chapter, selectedVariant: .medium, selectedTone: .gentle))
        }
        print(
            "PERF catalog-max fixture (\(payload.count / 1_024) KB)"
                + " | chapter JSON decode=\(ReaderPerfClock.format(decodeCost))"
                + " | resolve + build=\(ReaderPerfClock.format(preRenderCost))"
                + " | ratio=\(String(format: "%.3f", ReaderPerfClock.ratio(preRenderCost, decodeCost)))"
        )
        #expect(ReaderPerfClock.ratio(preRenderCost, decodeCost) <= 1.0)
    }
}

// MARK: - Measurement

enum ReaderPerfClock {
    static func median(iterations: Int, _ body: () -> Void) -> Duration {
        body()
        var samples: [Duration] = []
        for _ in 0..<iterations {
            let start = ContinuousClock.now
            body()
            samples.append(ContinuousClock.now - start)
        }
        return samples.sorted()[samples.count / 2]
    }

    static func format(_ duration: Duration) -> String {
        let micros = Double(duration.components.attoseconds) / 1_000_000_000_000
            + Double(duration.components.seconds) * 1_000_000
        return String(format: "%.1f µs", micros)
    }

    static func ratio(_ value: Duration, _ reference: Duration) -> Double {
        let referenceSeconds = seconds(reference)
        guard referenceSeconds > 0 else { return .infinity }
        return seconds(value) / referenceSeconds
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
    }
}

// MARK: - Fixture

/// A chapter payload the size a real authored chapter reaches: three depth
/// variants, three tones per string, and the full complement of takeaways,
/// examples, bullets and prompts.
private func makeLargeChapterJSON(
    keyTakeaways: Int,
    examples: Int,
    bullets: Int,
    prompts: Int
) -> Data {
    func toned(_ label: String) -> String {
        """
        {"gentle": "\(sentence(label, "gentle"))", \
        "direct": "\(sentence(label, "direct"))", \
        "competitive": "\(sentence(label, "competitive"))"}
        """
    }
    func tonedArray(_ label: String, count: Int) -> String {
        (0..<count).map { toned("\(label)-\($0)") }.joined(separator: ", ")
    }
    func plainArray(_ label: String, count: Int) -> String {
        (0..<count).map { "\"\(sentence("\(label)-\($0)", "plain"))\"" }.joined(separator: ", ")
    }

    func sentence(_ label: String, _ tone: String) -> String {
        // Long enough that string handling is real work, short enough to stay readable.
        "\(label) [\(tone)] " + String(repeating: "the measured sentence carries real weight. ", count: 3)
    }

    func variantBody(_ name: String) -> String {
        let takeaways = (0..<keyTakeaways).map { index in
            """
            {"point": \(toned("takeaway-\(name)-\(index)")), \
            "moreDetails": \(toned("detail-\(name)-\(index)"))}
            """
        }.joined(separator: ", ")
        return """
        {
            "chapterBreakdown": \(toned("breakdown-\(name)")),
            "importantSummary": "\(sentence("summary-\(name)", "plain"))",
            "summaryBullets": [\(plainArray("bullet-\(name)", count: bullets))],
            "takeaways": [\(plainArray("takeaway-plain-\(name)", count: 6))],
            "practice": [\(plainArray("practice-\(name)", count: 6))],
            "keyTakeaways": [\(takeaways)],
            "oneMinuteRecap": \(toned("recap-\(name)")),
            "activationPrompt": \(toned("activation-\(name)")),
            "selfCheckPrompts": [\(tonedArray("selfcheck-\(name)", count: prompts))],
            "reflectionPrompts": [\(tonedArray("reflect-\(name)", count: prompts))]
        }
        """
    }

    let exampleList = (0..<examples).map { index in
        """
        {"exampleId": "ex-\(index)", "title": "Example \(index)",
         "scenario": \(toned("scenario-\(index)")),
         "whatToDo": \(toned("step-\(index)")),
         "whyItMatters": \(toned("why-\(index)")),
         "contexts": ["work", "home"], "category": "practice"}
        """
    }.joined(separator: ", ")

    let json = """
    {
        "chapterId": "perf-ch-1",
        "number": 1,
        "title": "A Realistically Sized Chapter",
        "readingTimeMinutes": 14,
        "activeVariant": "medium",
        "availableVariants": ["easy", "medium", "hard"],
        "content": \(variantBody("medium")),
        "contentVariants": {
            "easy": \(variantBody("easy")),
            "medium": \(variantBody("medium")),
            "hard": \(variantBody("hard"))
        },
        "examples": [\(exampleList)]
    }
    """
    return Data(json.utf8)
}
