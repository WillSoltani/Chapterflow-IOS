import Foundation
import Testing
import SwiftData
import os
import CoreKit
import Models
@testable import Networking
@testable import AIFeature

// MARK: - Deployed Ask fixtures

/// Bodies the deployed Ask route sends, copied from
/// `~/cf-wt/backend-ref/app/app/api/book/books/[bookId]/ask/route.ts` (@ `ef6f6a7ee`):
/// - success headers `:237-244` (cached exit) and `:384-391` (live exit):
///   `Content-Type: text/event-stream`, `Cache-Control: no-cache`, `Connection: keep-alive`;
/// - `token` events `:226-228` (cached, ~3-word chunks) and `:300-305` (live, one
///   per text delta), each `data: {"type":"token","text":…}\n\n` (JSON.stringify
///   key order: `type`, then `text`);
/// - `done` `:231-232` / `:309-311`: `data: {"type":"done"}\n\n`;
/// - the mid-stream failure `:336-341`: `data: {"type":"error","message":…,"retryable":true}\n\n`,
///   then close with no `done`; message alternatives `:328-334`;
/// - error envelopes via `bookErr` (`_lib/http.ts:141-153`, `lib/api/error-envelope.ts:43-66`):
///   429 `question_limit` `:101-104` / `:266-269`, 503 `ai_unavailable` `:107-110`,
///   400 `invalid_question` `:46-49`, 404 `book_not_found` `:121-124`.
enum DeployedAsk {
    static let sseHeaders = [
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        "Connection": "keep-alive",
    ]

    static func tokenLine(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return #"data: {"type":"token","text":"\#(escaped)"}"# + "\n\n"
    }

    static let doneLine = #"data: {"type":"done"}"# + "\n\n"

    /// `route.ts:330` (the default curated message, `retryable: true`, `:338`).
    static let errorMessage = "Something went wrong reaching the assistant. Please try again."
    static let errorLine = #"data: {"type":"error","message":"\#(errorMessage)","retryable":true}"# + "\n\n"

    /// Cached exit (`:209-235`): the cached answer in ~3-word chunks, then `done`.
    static let cachedTokens = ["In Chapter 3, ", "Clear argues that ", "identity drives behaviour. ", "See also [Ch. 5]."]
    /// Live exit (`:300-311`): one token per model text delta, then `done`.
    static let liveTokens = ["In", " Chapter 3", ", Clear\u{2019}s loop", " \u{2014} cue, craving", " and reward \u{1F4D8}."]

    static func answerBody(_ tokens: [String]) -> String { tokens.map(tokenLine).joined() + doneLine }
    /// A live stream that fails mid-answer: tokens, the `error` event, close (no `done`).
    static func failedBody(_ tokens: [String]) -> String { tokens.map(tokenLine).joined() + errorLine }
    /// A stream that closes after tokens with neither `done` nor `error`.
    static func truncatedBody(_ tokens: [String]) -> String { tokens.map(tokenLine).joined() }

    static func envelope(_ code: String, _ message: String) -> Data {
        Data(#"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"req-0123456789abcdefghij"}}"#.utf8)
    }

    static let questionLimitMessage = "Daily question limit reached (5/day)"
}

// MARK: - URLProtocol stub (AIFeature-local; NetworkingTests' stub is not visible here)

/// Serves one canned response per request path and records each request body.
/// Paths are unique per test (a fresh book id), so parallel tests never share a stub.
final class AskStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Stub: Sendable {
        var status: Int
        var headers: [String: String]
        /// Delivered as separate `didLoad` calls, in order.
        var chunks: [Data]
    }

    private struct State {
        var stubs: [String: Stub] = [:]
        var bodies: [String: [Data]] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func stub(path: String, _ stub: Stub) {
        state.withLock { $0.stubs[path] = stub }
    }

    static func bodies(path: String) -> [Data] {
        state.withLock { $0.bodies[path] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let body = Self.readBody(of: request)
        let stub = Self.state.withLock { state -> Stub? in
            state.bodies[path, default: []].append(body)
            return state.stubs[path]
        }
        guard let stub, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

actor AskStubTokens: TokenProviding {
    func validToken() async throws -> String? { "stub-id-token" }
    func refresh() async throws {}
    func stepUp() async throws {}
    func reportSessionError(_ error: AppError) async {}
}

enum AskStub {
    /// An `APIClient` over ``AskStubURLProtocol`` with the default (real) clock:
    /// a fake clock that advances instantly would fire the stream watchdog at once.
    static func client() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AskStubURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "https://app.chapterflow.ca/app/api")!,
            tokenProvider: AskStubTokens(),
            session: URLSession(configuration: configuration),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
    }

    /// A fresh book id and its Ask URL path (under the `/app/api` base), so each
    /// test owns its stub.
    static func freshBook() -> (bookId: String, path: String) {
        let bookId = "b-\(UUID().uuidString.lowercased())"
        return (bookId, "/app/api/book/books/\(bookId)/ask")
    }

    /// `body` split into chunks at `cuts` (byte offsets), as a proxy or the
    /// network may deliver it.
    static func chunks(_ body: String, cuts: [Int] = []) -> [Data] {
        let bytes = Array(body.utf8)
        let bounds = ([0] + cuts.filter { $0 > 0 && $0 < bytes.count } + [bytes.count])
        return zip(bounds, bounds.dropFirst()).map { Data(bytes[$0..<$1]) }
    }
}

// MARK: - Consent

enum TestConsent {
    /// A private, empty consent store (default denied).
    static func store() -> AIProcessingConsent {
        AIProcessingConsent(suiteName: "ai-feature-tests-\(UUID().uuidString)")
    }

    /// A private store in which `repository`'s account has already agreed.
    static func granted(for repository: any AIRepository) -> AIProcessingConsent {
        granted(repository.consentNamespace)
    }

    /// A private store in which `namespace` has already agreed.
    static func granted(_ namespace: String = ScriptedAIRepository.defaultNamespace) -> AIProcessingConsent {
        let consent = store()
        consent.grant(forAccount: namespace)
        return consent
    }
}

// MARK: - Scripted repository

/// An ``AIRepository`` that records every `askBook` call (synchronously, at the
/// call) and plays a scripted stream per call. A script can hold the stream open
/// until the test releases or cancels it.
final class ScriptedAIRepository: AIRepository, @unchecked Sendable {
    static let defaultNamespace = "account-v1-scripted"

    enum Script: Sendable {
        /// Tokens, then `done`.
        case answer([String])
        /// Tokens, then the stream fails with `error`.
        case fail([String], any Error & Sendable)
        /// Tokens, then the stream finishes with neither `done` nor an error.
        case closeWithoutDone([String])
        /// Tokens, then the stream stays open until cancelled.
        case hang([String])
    }

    struct Call: Sendable {
        let bookId: String
        let question: String
        let selectionContext: String?
        let tone: String?
        let history: [AskConversationTurn]?
    }

    nonisolated let accountID: String
    nonisolated let consentNamespace: String
    nonisolated let historyContainer: ModelContainer? = nil

    private struct State {
        var scripts: [Script]
        var calls: [Call] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        _ scripts: [Script] = [.answer(["An answer citing Chapter 2."])],
        accountID: String = "scripted-account",
        consentNamespace: String = ScriptedAIRepository.defaultNamespace
    ) {
        self.accountID = accountID
        self.consentNamespace = consentNamespace
        self.state = OSAllocatedUnfairLock(initialState: State(scripts: scripts))
    }

    var calls: [Call] { state.withLock { $0.calls } }

    func askBook( // swiftlint:disable:this function_parameter_count
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        chapterNumber: Int?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error> {
        let script = state.withLock { state -> Script in
            state.calls.append(Call(
                bookId: bookId,
                question: question,
                selectionContext: selectionContext,
                tone: tone,
                history: history
            ))
            // The last script repeats once the list runs out.
            return state.scripts.count > 1 ? state.scripts.removeFirst() : state.scripts[0]
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                switch script {
                case .answer(let tokens):
                    tokens.forEach { continuation.yield(.token($0)) }
                    continuation.yield(.done)
                    continuation.finish()
                case .fail(let tokens, let error):
                    tokens.forEach { continuation.yield(.token($0)) }
                    continuation.finish(throwing: error)
                case .closeWithoutDone(let tokens):
                    tokens.forEach { continuation.yield(.token($0)) }
                    continuation.finish()
                case .hang(let tokens):
                    tokens.forEach { continuation.yield(.token($0)) }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    continuation.finish(throwing: CancellationError())
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func depthRecommendation(bookId: String) async throws -> DepthRecommendation {
        FakeAIRepository.sampleDepthRecommendation
    }
}

/// Polls `condition` on the main actor for up to five seconds of real time.
@MainActor
func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<1_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// Reads an AIFeature source file (for structural pins on fixed copy).
enum AskSourceFile {
    static func read(_ relativePath: String) throws -> String {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let file = tests
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AIFeature")
            .appendingPathComponent(relativePath)
        return try String(contentsOf: file, encoding: .utf8)
    }
}
