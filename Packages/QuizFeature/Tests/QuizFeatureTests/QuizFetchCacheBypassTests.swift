import Foundation
import Network
import SwiftData
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import QuizFeature

/// The quiz GET is never answered from `URLCache`, so a cached 200 is never
/// counted as the server's confirmation (V3-07, inside CACHE; red-team Z2).
///
/// The deployed quiz route answers
/// `response.headers.set("Cache-Control", "private, max-age=10, stale-while-revalidate=30");`
/// (`app/app/api/book/books/[bookId]/chapters/[chapterNumber]/quiz/route.ts:148`).
/// The session here keeps a `URLCache` on purpose (a session built like
/// `URLSession.shared`, where pre-package residue lives): the repository's own
/// request must bypass it whatever session it rides. Measured at a real loopback
/// origin, because a `URLProtocol` stub is asked for every request whatever the
/// cache holds (Networking `APIClientCacheBypassTests`).
@Suite("Quiz GET bypasses URLCache", .serialized)
@MainActor
struct QuizFetchCacheBypassTests {

    /// The deployed quiz GET body (`_lib/quiz-session.ts:438-509` inside the
    /// route's `{quiz, progress}` envelope, `quiz/route.ts:126-150`) for a
    /// cooling-down chapter whose server `result` reports `score`.
    private static func body(score: Int, correct: Int, passed: Bool, status: String) -> String {
        """
        {"quiz":{"chapterId":"ch-cb-1","chapterNumber":1,"title":"Chapter 1","passingScorePercent":80,"status":"\(status)",
          "attemptNumber":1,"nextAttemptNumber":2,"attemptsCount":1,"failureStreak":1,"cooldownSeconds":42,
          "nextAttemptAvailableAt":"2026-01-01T00:01:00.000Z","highestScorePercent":\(score),"unlockedNextChapter":\(passed),
          "latestAttemptAt":"2026-01-01T00:00:00.000Z",
          "questions":[{"questionId":"q1","prompt":"First?","choices":[{"choiceId":"c1a","text":"A"},{"choiceId":"c1b","text":"B"}]},
           {"questionId":"q2","prompt":"Second?","choices":[{"choiceId":"c2a","text":"A"},{"choiceId":"c2b","text":"B"}]}],
          "result":{"attemptNumber":1,"scorePercent":\(score),"correctAnswers":\(correct),"totalQuestions":2,"passed":\(passed),
            "submittedAt":"2026-01-01T00:00:00.000Z"},
          "history":[]},
         "progress":{"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
        """
    }

    /// A session configured like `URLSession.shared`: a cache and the protocol cache policy.
    private static func cachingSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 4_000_000, diskCapacity: 0)
        configuration.requestCachePolicy = .useProtocolCachePolicy
        return URLSession(configuration: configuration)
    }

    private func model(client: APIClient, container: ModelContainer) -> QuizModel {
        let repository = LiveQuizRepository(
            client: client,
            container: container,
            reachability: ReachabilityService(),
            accountID: "account-a",
            connectivityCheck: { true }
        )
        return QuizModel(bookId: "b-cache", chapterNumber: 1, repository: repository)
    }

    @Test("a reopen inside max-age=10 reaches the transport, and only the transport's answer is confirmed")
    func reopenReachesTheTransport() async throws {
        let origin = try await QuizRouteOrigin.start(bodies: [
            Self.body(score: 50, correct: 1, passed: false, status: "cooldown"),
            Self.body(score: 100, correct: 2, passed: true, status: "passed"),
        ])
        defer { origin.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(origin.port)/app/api"))
        let client = APIClient(
            baseURL: base,
            tokenProvider: QuizBearer(),
            session: Self.cachingSession(),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
        let container = try PersistenceController(storage: .inMemory).container

        let first = model(client: client, container: container)
        await first.load()
        #expect(first.serverRecordedScore == RecordedQuizAttempt(scorePercent: 50, correctAnswers: 1, totalQuestions: 2, passed: false))

        // Reopen within the route's 10-second window: the server has moved on.
        let reopened = model(client: client, container: container)
        await reopened.load()

        #expect(origin.requestCount == 2, "the reopen must reach the transport, not URLCache")
        #expect(
            reopened.serverRecordedScore == RecordedQuizAttempt(scorePercent: 100, correctAnswers: 2, totalQuestions: 2, passed: true),
            "only what the transport answered may be counted as the server's record"
        )
        #expect(reopened.session?.status == .passed)
    }

    /// The deployed stale-attempt refusal: `BookApiError(409, "quiz_session_stale",
    /// "This quiz session is out of date. Refresh and try again.")`
    /// (`app/app/api/book/_lib/quiz-submit-service.ts:439-445`), in the
    /// `withBookApiErrors` envelope (`lib/api/error-envelope.ts:43-67`).
    private static let staleEnvelope = #"{"error":{"code":"quiz_session_stale","message":"This quiz session is out of date. Refresh and try again.","requestId":"req-409"}}"#

    /// A ready attempt `attempt` of the same chapter, with no server result yet.
    private static func readyBody(attempt: Int) -> String {
        """
        {"quiz":{"chapterId":"ch-cb-1","chapterNumber":1,"title":"Chapter 1","passingScorePercent":80,"status":"ready",
          "attemptNumber":\(attempt),"nextAttemptNumber":\(attempt),"attemptsCount":\(attempt - 1),"failureStreak":0,"cooldownSeconds":0,
          "nextAttemptAvailableAt":"2026-01-01T00:01:00.000Z","highestScorePercent":50,"unlockedNextChapter":false,
          "latestAttemptAt":"2026-01-01T00:00:00.000Z",
          "questions":[{"questionId":"q1","prompt":"First?","choices":[{"choiceId":"c1a","text":"A"},{"choiceId":"c1b","text":"B"}]},
           {"questionId":"q2","prompt":"Second?","choices":[{"choiceId":"c2a","text":"A"},{"choiceId":"c2b","text":"B"}]}],
          "result":null,"history":[]},
         "progress":{"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
        """
    }

    @Test("the stale-submit refresh GET inside max-age=10 reaches the transport, and only the transport's session is adopted")
    func staleRefreshReachesTheTransport() async throws {
        let origin = try await QuizRouteOrigin.start(replies: [
            .init(status: 200, body: Self.readyBody(attempt: 2)),
            .init(status: 409, body: Self.staleEnvelope),
            .init(status: 200, body: Self.readyBody(attempt: 3)),
        ])
        defer { origin.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(origin.port)/app/api"))
        let client = APIClient(
            baseURL: base,
            tokenProvider: QuizBearer(),
            session: Self.cachingSession(),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
        let container = try PersistenceController(storage: .inMemory).container
        let repository = LiveQuizRepository(
            client: client,
            container: container,
            reachability: ReachabilityService(),
            accountID: "account-a",
            connectivityCheck: { true }
        )

        // The quiz GET's 200 lands in the session's URLCache under `max-age=10`.
        let opened = try await repository.getQuiz(bookId: "b-cache", n: 1, tone: nil)
        let session = opened.quiz
        try #require(session.attemptNumber == 2)

        let outcome = try await repository.submitAttempt(
            bookId: "b-cache",
            n: 1,
            session: session,
            responses: [
                QuizAnswerSubmission(questionId: "q1", selectedChoiceId: "c1a"),
                QuizAnswerSubmission(questionId: "q2", selectedChoiceId: "c2b"),
            ]
        )

        #expect(origin.requestLines == [
            "GET /app/api/book/books/b-cache/chapters/1/quiz",
            "POST /app/api/book/me/quiz/b-cache/1/submit",
            "GET /app/api/book/books/b-cache/chapters/1/quiz",
        ], "the stale refresh must reach the transport, not URLCache")
        guard case .refreshedAfterStale(let loaded) = outcome else {
            Issue.record("expected the stale refresh, got \(outcome)")
            return
        }
        #expect(loaded.response.quiz.attemptNumber == 3,
                "only the transport's answer may be adopted as the server's session")
    }
}

// MARK: - Doubles

private struct QuizBearer: TokenProviding {
    func validToken() async throws -> String? { "token-account-a" }
    func refresh() async throws {}
    func stepUp() async throws {}
    func reportSessionError(_ error: AppError) async {}
}

/// A minimal HTTP/1.1 origin on 127.0.0.1 that answers each request with the
/// next scripted reply under the deployed quiz route's `Cache-Control`, reading
/// each request's whole body first (a POST's `Content-Length`).
private final class QuizRouteOrigin: @unchecked Sendable {
    struct Reply: Sendable {
        let status: Int
        let body: String
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "chapterflow.tests.quiz-route-origin")
    private let lock = NSLock()
    private let replies: [Reply]
    private var served = 0
    private var lines: [String] = []
    private(set) var port: UInt16 = 0

    var requestCount: Int { lock.withLock { served } }
    /// `METHOD /path` of every request answered, in order (query dropped).
    var requestLines: [String] { lock.withLock { lines } }

    private init(listener: NWListener, replies: [Reply]) {
        self.listener = listener
        self.replies = replies
    }

    static func start(bodies: [String]) async throws -> QuizRouteOrigin {
        try await start(replies: bodies.map { Reply(status: 200, body: $0) })
    }

    static func start(replies: [Reply]) async throws -> QuizRouteOrigin {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let origin = QuizRouteOrigin(listener: try NWListener(using: parameters), replies: replies)
        origin.listener.newConnectionHandler = { [origin] connection in origin.serve(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = QuizOriginOnce()
            origin.listener.stateUpdateHandler = { [origin] state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume(returning: origin.listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if resumed.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            origin.listener.start(queue: origin.queue)
        }
        origin.port = port
        return origin
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(connection, buffer: Data())
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let head = Self.completeRequestHead(in: buffer) {
                respond(connection, requestLine: head)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receiveRequest(connection, buffer: buffer)
            }
        }
    }

    /// The request line once the head and its `Content-Length` body are all in.
    private static func completeRequestHead(in buffer: Data) -> String? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return nil }
        let headerLines = head.components(separatedBy: "\r\n")
        let length = headerLines.dropFirst()
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
        guard buffer.count - end.upperBound >= length else { return nil }
        return headerLines.first
    }

    private func respond(_ connection: NWConnection, requestLine: String) {
        let parts = requestLine.split(separator: " ")
        let line = parts.count >= 2
            ? "\(parts[0]) \(parts[1].split(separator: "?", maxSplits: 1)[0])"
            : requestLine
        let index = lock.withLock { () -> Int in
            served += 1
            lines.append(line)
            return served - 1
        }
        let reply = replies[min(index, replies.count - 1)]
        let body = Data(reply.body.utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let reason = reply.status == 200 ? "OK" : "Conflict"
        let head = "HTTP/1.1 \(reply.status) \(reason)\r\n"
            + "Content-Type: application/json\r\n"
            + "Cache-Control: private, max-age=10, stale-while-revalidate=30\r\n"
            + "Date: \(formatter.string(from: Date()))\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// Resumes a continuation at most once from a callback that can fire repeatedly.
private final class QuizOriginOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}
