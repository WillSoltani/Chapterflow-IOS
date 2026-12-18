import CoreKit
import Foundation
import Persistence
import Synchronization
import Testing
import Networking
import Models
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

        // Kept for the contract inventory with no production caller (QEVENT).
        let event = try Endpoints.postQuizEvent(
            bookId: "b-ah",
            n: 1,
            event: .nextChapterClicked
        )
        #expect(event.path == "/book/me/quiz/b-ah/1/events")
        #expect(event.method == HTTPMethod.post)
    }

    // MARK: QEVENT (CR1-contract-decode-exhaustive-17)
    //
    // The deployed events route, `me/quiz/[bookId]/[chapterNumber]/events/route.ts:30-49`
    // at `ef6f6a7ee`, accepts exactly `quiz_explanation_opened` (with a non-blank
    // `questionId`) and `next_chapter_clicked`; anything else is 400 `invalid_event`.
    // The server records `quiz_passed` / `quiz_failed` itself on submit
    // (`_lib/quiz-submit-service.ts:821`), so the app posts nothing after grading.

    @Test("A graded pass, a graded fail and a stale refresh send no quiz event")
    @MainActor
    func aGradedSubmitSendsNoQuizEvent() async throws {
        for scenario in QuizEventScenario.allCases {
            let client = MockAPIClient()
            let session = quizEventSession(attempt: 2)
            switch scenario {
            case .pass, .fail:
                try await client.setStub(quizEventResult(passed: scenario == .pass), for: quizEventSubmitPath)
            case .staleRefresh:
                await client.setStub(
                    .failure(.server(code: "quiz_session_stale", message: "Refresh required", requestId: nil)),
                    for: quizEventSubmitPath
                )
                try await client.setStub(
                    QuizResponse(quiz: quizEventSession(attempt: 3), progress: quizEventProgress),
                    for: "/book/books/b-ev/chapters/1/quiz"
                )
            }
            let repository = LiveQuizRepository(
                client: client, container: try PersistenceController(storage: .inMemory).container,
                reachability: ReachabilityService(), accountID: "account-a", connectivityCheck: { true }
            )
            let model = QuizModel(bookId: "b-ev", chapterNumber: 1, repository: repository)
            model.injectActiveForPreview(session: session, isOnline: true)
            model.selectAnswer("c-1", for: "q-1")
            await model.waitForDraftSave()
            await model.submit()
            #expect(model.phase == (scenario == .staleRefresh ? .active : .result), "\(scenario)")
            #expect(await client.recordedEndpoints.contains { $0.path == quizEventSubmitPath }, "\(scenario)")

            // Bounded: a fire-and-forget post gets every chance to reach the wire.
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
            while ContinuousClock.now < deadline {
                if await client.recordedEndpoints.contains(where: { $0.path.hasSuffix("/events") }) { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let events = await client.recordedEndpoints.filter { $0.path.hasSuffix("/events") }
            #expect(events.isEmpty, "\(scenario) sent \(events.map(\.path))")
        }
    }

    @Test("The quiz event payload encodes only the deployed event types")
    func quizEventPayloadEncodesOnlyDeployedTypes() throws {
        let opened = try #require(QuizEventPayload.explanationOpened(questionId: " q1 "))
        #expect(try encodedObject(opened) == ["eventType": "quiz_explanation_opened", "questionId": "q1"])
        #expect(try encodedObject(.nextChapterClicked) == ["eventType": "next_chapter_clicked"])
        // The route rejects a blank questionId (`events/route.ts:39-49`).
        #expect(QuizEventPayload.explanationOpened(questionId: "") == nil)
        #expect(QuizEventPayload.explanationOpened(questionId: "  ") == nil)

        // No free-form payload can be built anywhere in QuizFeature, and nothing
        // in it posts one.
        let types = try quizFeatureSource("QuizTypes.swift")
        #expect(
            types.components(separatedBy: "init(eventType").count
                == types.components(separatedBy: "private init(eventType").count,
            "QuizEventPayload offers a non-private free-form eventType initializer"
        )
        let sources = try quizFeatureSourceFiles()
        #expect(sources.count >= 5, "no QuizFeature sources found to scan")
        for (name, contents) in sources where name != "QuizTypes.swift" {
            #expect(!contents.contains("QuizEventPayload("), "\(name) builds a QuizEventPayload")
            #expect(!contents.contains("postEvent("), "\(name) posts a quiz event")
        }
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

// MARK: - Adoption is wired, not assumed

/// The quiz screen's ONE guaranteed connectivity wire.
///
/// Before this, the only production adopter was `QuizView`'s
/// `@Environment(ReachabilityService.self)`, read inside a sheet presented from
/// a full-screen cover — two presentation boundaries from the injection, with
/// no test of any kind covering the hop. If it had resolved nil, `isOnline`
/// would have kept the `{ true }` default forever: an online banner, an online
/// VoiceOver label and a Submit button in airplane mode, none of it measured.
///
/// ``QuizModel/load()`` now adopts ``QuizRepository/connectivityProbe()``, which
/// `LiveQuizRepository` answers with the very closure it reads before putting a
/// submit on the wire. These tests are that wire's proof, and they mount no
/// view and no environment at all.
@Suite("Quiz connectivity adoption")
@MainActor
struct QuizConnectivityAdoptionTests {

    private static func loadableQuiz() -> QuizResponse {
        QuizResponse(
            quiz: QuizClientSession(
                sessionId: "sess-1",
                attemptNumber: 2,
                nextAttemptNumber: 2,
                status: .ready,
                questions: [
                    QuizQuestion(
                        questionId: "q-1",
                        prompt: "Prompt",
                        choices: [
                            QuizChoice(choiceId: "c-1-a", text: "a"),
                            QuizChoice(choiceId: "c-1-b", text: "b"),
                        ]
                    ),
                ],
                passingScorePercent: 70,
                bookId: "b-test",
                chapterNumber: 1,
                tone: nil
            ),
            progress: BookProgress(
                currentChapterNumber: 1,
                unlockedThroughChapterNumber: 1,
                completedChapters: [],
                bestScoreByChapter: [:],
                preferredVariant: nil,
                progressRev: 1
            )
        )
    }

    @Test("load() adopts the repository's probe with no environment in sight")
    func loadAdoptsTheRepositoryProbe() async {
        let repository = FakeQuizRepository(quiz: Self.loadableQuiz())
        await repository.setConnectivityProbe { false }
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)
        #expect(model.isOnline, "before load the model has only the default")

        await model.load()

        #expect(model.phase == .active)
        #expect(model.isOnline == false, "load must adopt what the repository measures")
        #expect(
            QuizView.primaryAction(
                recorded: nil,
                unlockConfirmed: false,
                requiresServerRefresh: false,
                isOnline: model.isOnline
            ) == .saveDraft,
            "the button the user sees follows the measured value, not the default"
        )
        #expect(QuizView.refreshAccessibilityLabel(isOnline: model.isOnline)
            != QuizView.refreshAccessibilityLabel(isOnline: true))
    }

    @Test("a load that fails still leaves connectivity measured")
    func failedLoadStillAdopts() async {
        let repository = FakeQuizRepository(error: .offline)
        await repository.setConnectivityProbe { false }
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)

        await model.load()

        guard case .error = model.phase else {
            Issue.record("Expected the forced error to surface")
            return
        }
        #expect(model.isOnline == false, "adoption happens before the request, not after it")
    }

    @Test("the adopted probe stays live — it is the repository's closure, not a snapshot")
    func adoptedProbeIsLive() async {
        let connected = Mutex(true)
        let repository = FakeQuizRepository(quiz: Self.loadableQuiz())
        await repository.setConnectivityProbe { connected.withLock { $0 } }
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)

        await model.load()
        #expect(model.isOnline)

        connected.withLock { $0 = false }
        model.refreshConnectivity()
        #expect(model.isOnline == false, "a later path change is read through the adopted probe")
    }

    @Test("a submit the repository declines to transmit re-reads the probe")
    func refusedSubmitRepublishesMeasuredConnectivity() async {
        let connected = Mutex(true)
        let repository = FakeQuizRepository(quiz: Self.loadableQuiz(), offlineSubmit: true)
        await repository.setConnectivityProbe { connected.withLock { $0 } }
        let model = QuizModel(bookId: "b-test", chapterNumber: 1, repository: repository)
        await model.load()
        #expect(model.isOnline)

        // The path drops while the user is answering. Nothing signals this
        // screen: no environment, no monitor, no onChange.
        connected.withLock { $0 = false }
        model.selectAnswer("c-1-b", for: "q-1")
        await model.submit()

        #expect(model.draftState == .savedRequiresConnection)
        #expect(await repository.networkSubmitCount == 0, "no user work reached the wire")
        #expect((await repository.savedDraft).isEmpty == false, "and none of it was dropped")
        #expect(
            model.isOnline == false,
            "the refusal is followed by a fresh READ of the probe, not an inference"
        )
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

// MARK: - QEVENT fixtures

private enum QuizEventScenario: CaseIterable { case pass, fail, staleRefresh }

private let quizEventSubmitPath = "/book/me/quiz/b-ev/1/submit"

private let quizEventProgress = BookProgress(
    currentChapterNumber: 1, unlockedThroughChapterNumber: 1, completedChapters: [],
    bestScoreByChapter: [:], preferredVariant: nil, progressRev: 1
)

private func quizEventSession(attempt: Int) -> QuizClientSession {
    QuizClientSession(
        sessionId: "ev-\(attempt)", attemptNumber: attempt, nextAttemptNumber: attempt, status: .ready,
        questions: [
            QuizQuestion(
                questionId: "q-1", prompt: "Prompt",
                choices: [QuizChoice(choiceId: "c-1", text: "One"), QuizChoice(choiceId: "c-2", text: "Two")]
            ),
        ],
        passingScorePercent: 70, bookId: "b-ev", chapterNumber: 1, tone: nil
    )
}

private func quizEventResult(passed: Bool) -> QuizAttemptResult {
    QuizAttemptResult(
        passed: passed, scorePercent: passed ? 100 : 0, correctCount: passed ? 1 : 0, totalQuestions: 1,
        cooldownSeconds: passed ? 0 : 60, nextEligibleAttemptAt: nil, unlockedNextChapter: passed,
        questionResults: [
            QuizQuestionResult(
                questionId: "q-1", selectedChoiceId: "c-1",
                correctChoiceId: passed ? "c-1" : "c-2", isCorrect: passed
            ),
        ]
    )
}

private func encodedObject(_ payload: QuizEventPayload) throws -> [String: String] {
    let data = try JSONEncoder().encode(payload)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
}
