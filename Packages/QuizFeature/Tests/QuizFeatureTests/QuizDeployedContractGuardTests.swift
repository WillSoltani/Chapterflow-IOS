import Foundation
import Synchronization
import Testing
import Networking
@testable import QuizFeature

/// Guards that keep QuizFeature's wire surface tied to routes the deployed
/// backend actually serves, and keep its connectivity story on the one shared
/// path monitor.
///
/// The deployed quiz routes, read from the backend checkout at the pinned
/// revision `ef6f6a7eea4fcba14c676e135b5567c77b911a64`
/// (`WillSoltani/ChapterFlow`, routes are DOUBLE-NESTED under `app/app/api`):
///
/// | route                                  | backend file                                                  |
/// | -------------------------------------- | ------------------------------------------------------------- |
/// | `GET  /book/books/{}/chapters/{}/quiz` | `book/books/[bookId]/chapters/[chapterNumber]/quiz/route.ts`   |
/// | `POST /book/me/quiz/{}/{}/submit`      | `book/me/quiz/[bookId]/[chapterNumber]/submit/route.ts`        |
/// | `POST /book/me/quiz/{}/{}/events`      | `book/me/quiz/[bookId]/[chapterNumber]/events/route.ts`        |
/// | `POST /book/me/quiz/{}/{}/check`       | `book/me/quiz/[bookId]/[chapterNumber]/check/route.ts`         |
///
/// There is no `/book/books/{}/chapters/{}/quiz/check` route and never was:
/// `find app/app/api -path "*quiz*" -name route.ts` returns exactly the four
/// files above. A producer aimed at it can only 404, which is why this suite
/// asserts over EVERY path literal in the file rather than pinning one symbol —
/// pinning a symbol is what let the wrong path live in the tree.
@Suite("Quiz producers match the deployed backend")
struct QuizDeployedContractGuardTests {

    /// Structural templates (`{}` per path parameter) of the deployed quiz routes.
    static let deployedQuizRoutes: Set<String> = [
        "/book/books/{}/chapters/{}/quiz",
        "/book/me/quiz/{}/{}/submit",
        "/book/me/quiz/{}/{}/events",
        "/book/me/quiz/{}/{}/check",
    ]

    @Test("Every path literal in Endpoints+Quiz.swift names a route the backend serves")
    func everyQuizProducerTargetsADeployedRoute() throws {
        let source = try quizFeatureSource("Endpoints+Quiz.swift")
        let templates = try pathTemplates(in: source)
        // A regex that matched nothing would pass vacuously.
        #expect(templates.count >= 2, "no path literals found in Endpoints+Quiz.swift")
        for template in templates {
            #expect(
                Self.deployedQuizRoutes.contains(template),
                "\(template) is not a route the deployed backend serves"
            )
        }
    }

    @Test("The submit and events producers keep their deployed paths")
    func survivingProducersKeepDeployedPaths() throws {
        let submit = try Endpoints.submitQuiz(
            bookId: "b-ah",
            n: 1,
            attemptNumber: 2,
            responses: [QuizAnswerSubmission(questionId: "q-1", selectedChoiceId: "c-1-a")]
        )
        #expect(submit.path == "/book/me/quiz/b-ah/1/submit")
        #expect(submit.method == HTTPMethod.post)

        let event = try Endpoints.postQuizEvent(
            bookId: "b-ah",
            n: 1,
            event: QuizEventPayload(eventType: "quiz_passed")
        )
        #expect(event.path == "/book/me/quiz/b-ah/1/events")
        #expect(event.method == HTTPMethod.post)
    }

    @Test("QuizFeature starts no path monitor of its own")
    func quizFeatureOwnsNoPathMonitor() throws {
        let sources = try quizFeatureSourceFiles()
        #expect(sources.count >= 5, "no QuizFeature sources found to scan")
        for (name, contents) in sources {
            // Line-scoped so `import Networking` cannot read as `import Network`.
            let lines = contents.split(separator: "\n", omittingEmptySubsequences: false)
            let monitors = lines.filter {
                $0.contains("NWPathMonitor")
                    || $0.trimmingCharacters(in: .whitespaces) == "import Network"
                    || $0.trimmingCharacters(in: .whitespaces) == "@preconcurrency import Network"
            }
            #expect(
                monitors.isEmpty,
                """
                \(name) reaches for its own Network path monitor. Connectivity comes \
                from the one shared CoreKit ReachabilityService through an injected \
                @Sendable () -> Bool probe (NET-02); a second monitor both duplicates \
                the observer and leaks when it is replaced without being cancelled. \
                Offending lines: \(monitors.map(String.init))
                """
            )
        }
    }
}

/// The quiz screen's connectivity state, which drives the offline banner and
/// turns the primary action into "save draft", comes from the NET-02 injected
/// probe — a measured value, never an assumption.
@Suite("Quiz connectivity")
@MainActor
struct QuizConnectivityTests {

    @Test("isOnline reports what the probe measured")
    func isOnlineReportsTheProbe() {
        let model = QuizModel(
            bookId: "b-test",
            chapterNumber: 1,
            repository: FakeQuizRepository(),
            isConnected: { false }
        )
        model.refreshConnectivity()
        #expect(model.isOnline == false)
    }

    @Test("A probe change is published on the next read")
    func probeChangeIsPublished() {
        let connected = Mutex(false)
        let model = QuizModel(
            bookId: "b-test",
            chapterNumber: 1,
            repository: FakeQuizRepository(),
            isConnected: { connected.withLock { $0 } }
        )
        model.refreshConnectivity()
        #expect(model.isOnline == false)

        connected.withLock { $0 = true }
        model.refreshConnectivity()
        #expect(model.isOnline)
    }

    @Test("Adopting a probe publishes it, and adopting twice keeps the last one")
    func adoptingTwiceKeepsTheLastProbe() {
        let model = QuizModel(
            bookId: "b-test",
            chapterNumber: 1,
            repository: FakeQuizRepository()
        )
        #expect(model.isOnline, "the default probe answers true")

        model.adoptConnectivityProbe { false }
        #expect(model.isOnline == false, "adopting publishes immediately")

        // The old implementation replaced an NWPathMonitor here without
        // cancelling it, so the discarded monitor kept delivering path updates
        // into the same model. A probe has nothing to keep running: the second
        // adopt is the only source left.
        model.adoptConnectivityProbe { true }
        #expect(model.isOnline)

        model.adoptConnectivityProbe { false }
        #expect(model.isOnline == false)
    }
}

// MARK: - Source access

private func quizFeatureSourcesRoot(file: StaticString = #filePath) -> URL {
    URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent() // QuizFeatureTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // QuizFeature (package root)
        .appendingPathComponent("Sources/QuizFeature")
}

private func quizFeatureSource(_ relativePath: String) throws -> String {
    try String(
        contentsOf: quizFeatureSourcesRoot().appendingPathComponent(relativePath),
        encoding: .utf8
    )
}

/// Every `.swift` file under `Sources/QuizFeature`, as (name, contents).
private func quizFeatureSourceFiles() throws -> [(String, String)] {
    let root = quizFeatureSourcesRoot()
    guard let walker = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: nil
    ) else {
        return []
    }
    var found: [(String, String)] = []
    for case let url as URL in walker where url.pathExtension == "swift" {
        found.append((url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)))
    }
    return found.sorted { $0.0 < $1.0 }
}

/// Path literals from `path: "…"`, with each `\(interpolation)` collapsed to
/// `{}` so parameter NAMES can never look like drift.
private func pathTemplates(in source: String) throws -> [String] {
    let literal = try NSRegularExpression(pattern: "path:\\s*\"([^\"]*)\"")
    let interpolation = try NSRegularExpression(pattern: "\\\\\\([^)]*\\)")
    let range = NSRange(source.startIndex..., in: source)
    return literal.matches(in: source, range: range).compactMap { match in
        guard let captured = Range(match.range(at: 1), in: source) else { return nil }
        let raw = String(source[captured])
        return interpolation.stringByReplacingMatches(
            in: raw,
            range: NSRange(raw.startIndex..., in: raw),
            withTemplate: "{}"
        )
    }
}
