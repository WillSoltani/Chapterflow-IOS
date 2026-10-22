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
}

// MARK: - Doubles

private struct QuizBearer: TokenProviding {
    func validToken() async throws -> String? { "token-account-a" }
    func refresh() async throws {}
    func stepUp() async throws {}
    func reportSessionError(_ error: AppError) async {}
}

/// A minimal HTTP/1.1 origin on 127.0.0.1 that answers each request with the
/// next scripted body under the deployed quiz route's `Cache-Control`.
private final class QuizRouteOrigin: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "chapterflow.tests.quiz-route-origin")
    private let lock = NSLock()
    private let bodies: [String]
    private var served = 0
    private(set) var port: UInt16 = 0

    var requestCount: Int { lock.withLock { served } }

    private init(listener: NWListener, bodies: [String]) {
        self.listener = listener
        self.bodies = bodies
    }

    static func start(bodies: [String]) async throws -> QuizRouteOrigin {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let origin = QuizRouteOrigin(listener: try NWListener(using: parameters), bodies: bodies)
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
        receiveHead(connection, buffer: Data())
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                respond(connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receiveHead(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection) {
        let index = lock.withLock { () -> Int in
            served += 1
            return served - 1
        }
        let body = Data(bodies[min(index, bodies.count - 1)].utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let head = "HTTP/1.1 200 OK\r\n"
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
