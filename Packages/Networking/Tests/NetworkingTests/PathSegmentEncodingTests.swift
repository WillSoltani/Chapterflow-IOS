import CoreKit
import Foundation
import Testing
@testable import Networking

// CL-061 (W6-WIRE-SAFETY). A caller-supplied path value reaches the API as one
// percent-encoded segment (RFC 3986 unreserved set); an empty, `.` or `..`
// segment is refused before any byte is sent; legitimate ids are byte-identical
// to what the app sent before this fix; and a source scan keeps every API path
// literal in Packages/*/Sources honest.

private struct AnyBody: Decodable, Sendable {}

extension NetworkingTests {
    private func recordedURL(for endpoint: Endpoint) async throws -> URL {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200, body: Data("{}".utf8)) }
        let (client, _) = TestFactory.client(maxRetries: 0)
        let _: AnyBody? = try? await client.send(endpoint)
        let request = try #require(StubURLProtocol.recordedRequests.first)
        return try #require(request.url)
    }

    // MARK: Encoding (red-team A)

    @Test("getBookState(bookId: \"abc?x=1\") sends no query and .../abc%3Fx%3D1/state")
    func queryDelimiterInValueIsEncoded() async throws {
        let url = try await recordedURL(for: Endpoints.getBookState(bookId: "abc?x=1"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.query == nil, "recorded \(url.absoluteString)")
        #expect(components.fragment == nil, "recorded \(url.absoluteString)")
        #expect(components.percentEncodedPath == "/book/me/books/abc%3Fx%3D1/state", "recorded \(url.absoluteString)")
    }

    @Test("a slash, fragment or percent in a value stays inside its one segment", arguments: [
        ("a/b", "/book/me/books/a%2Fb/state"),
        ("x#frag", "/book/me/books/x%23frag/state"),
        ("%2e%2e", "/book/me/books/%252e%252e/state"),
        ("caf\u{e9}", "/book/me/books/caf%C3%A9/state"),
        ("a b", "/book/me/books/a%20b/state"),
    ])
    func reservedCharactersAreEncoded(_ value: String, _ expectedPath: String) async throws {
        let url = try await recordedURL(for: Endpoints.getBookState(bookId: value))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.percentEncodedPath == expectedPath, "recorded \(url.absoluteString)")
        #expect(components.query == nil)
        #expect(components.fragment == nil)
    }

    @Test("the review-grade and quiz-adjacent factories that used .urlPathAllowed now encode / and ?")
    func formerURLPathAllowedSitesEncode() throws {
        let review = try Endpoints.gradeReviewCard(cardId: "a/../b?c", rating: 3)
        #expect(review.path == "/book/me/reviews/a%2F..%2Fb%3Fc")
        // The deployed card id shape (`_lib/fsrs-repo.ts:45`) is `<bookId>:chNN-<id>`;
        // the route decodes it (`me/reviews/[cardId]/route.ts:60`), so `%3A` is the same id.
        let card = try Endpoints.gradeReviewCard(cardId: "atomic-habits:ch01-c1", rating: 3)
        #expect(card.path == "/book/me/reviews/atomic-habits%3Ach01-c1")
    }

    @Test("every String-taking path factory encodes its value", arguments: [
        "getBook", "getChapter", "getBookState", "startBook", "acceptPairInvite", "getPair",
        "getUserJourney", "joinEvent", "getPublicProfile", "getGift",
    ])
    func factoriesEncode(_ name: String) throws {
        let hostile = "x?y#z/w"
        let encoded = "x%3Fy%23z%2Fw"
        let path: String
        switch name {
        case "getBook": path = Endpoints.getBook(id: hostile).path
        case "getChapter": path = Endpoints.getChapter(bookId: hostile, n: 2).path
        case "getBookState": path = Endpoints.getBookState(bookId: hostile).path
        case "startBook": path = try Endpoints.startBook(bookId: hostile).path
        case "acceptPairInvite": path = try Endpoints.acceptPairInvite(code: hostile).path
        case "getPair": path = Endpoints.getPair(partnerId: hostile).path
        case "getUserJourney": path = Endpoints.getUserJourney(id: hostile).path
        case "joinEvent": path = try Endpoints.joinEvent(eventId: hostile).path
        case "getPublicProfile": path = Endpoints.getPublicProfile(userId: hostile).path
        case "getGift": path = Endpoints.getGift(code: hostile).path
        default: Issue.record("unknown factory \(name)"); return
        }
        #expect(path.contains("/\(encoded)"), "\(name) built \(path)")
        #expect(!path.contains(hostile), "\(name) built \(path)")
    }

    // MARK: Refusal (red-team B)

    @Test("a dot or empty path value sends zero requests and throws .invalidInput", arguments: ["..", ".", ""])
    func dotAndEmptySegmentsAreRefused(_ value: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200, body: Data("{}".utf8)) }
        let (client, _) = TestFactory.client(maxRetries: 0)
        var thrown: (any Error)?
        do {
            let _: AnyBody = try await client.send(Endpoints.getBookState(bookId: value))
        } catch {
            thrown = error
        }
        #expect(StubURLProtocol.recordedRequests.isEmpty,
                "sent \(StubURLProtocol.recordedRequests.map { $0.url?.absoluteString ?? "?" })")
        var isInvalidInput = false
        if case .invalidInput? = thrown as? AppError { isInvalidInput = true }
        #expect(isInvalidInput, "threw \(String(describing: thrown))")
    }

    @Test("a raw percent-encoded dot segment in a path is refused too", arguments: [
        "/book/me/books/%2e%2e/state", "/book/me/books/%2E/state", "/book/me/books//state",
    ])
    func rawEncodedDotSegmentsAreRefused(_ path: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200, body: Data("{}".utf8)) }
        let (client, _) = TestFactory.client(maxRetries: 0)
        await #expect(throws: AppError.self) {
            let _: AnyBody = try await client.send(Endpoint(method: .get, path: path, requiresAuth: true))
        }
        #expect(StubURLProtocol.recordedRequests.isEmpty)
    }

    /// A path built without the encoder (a factory that forgot `pathSegment`)
    /// must not smuggle a query or fragment into the request: the pre-send
    /// check refuses a raw `?` or `#` in any segment (red-team B3).
    @Test("a raw query or fragment delimiter in a path sends zero requests and throws .invalidInput", arguments: [
        "/book/me/books/abc?x=1/state", "/book/me/books/abc#x/state", "/book/me/books/abc?x=1",
    ])
    func rawQueryOrFragmentDelimiterIsRefused(_ path: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200, body: Data("{}".utf8)) }
        let (client, _) = TestFactory.client(maxRetries: 0)
        var thrown: (any Error)?
        do {
            let _: AnyBody = try await client.send(Endpoint(method: .get, path: path, requiresAuth: true))
        } catch {
            thrown = error
        }
        #expect(StubURLProtocol.recordedRequests.isEmpty,
                "sent \(StubURLProtocol.recordedRequests.map { $0.url?.absoluteString ?? "?" })")
        var isInvalidInput = false
        if case .invalidInput? = thrown as? AppError { isInvalidInput = true }
        #expect(isInvalidInput, "threw \(String(describing: thrown))")
    }

    @Test("a streamed request with a dot segment sends nothing and finishes with .invalidInput")
    func streamedDotSegmentIsRefused() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200, body: Data("{}".utf8)) }
        let (client, _) = TestFactory.client(maxRetries: 0)
        var thrown: (any Error)?
        do {
            for try await _ in client.streamEvents(try Endpoints.askBook(bookId: "..", question: "q")) {}
        } catch {
            thrown = error
        }
        #expect(StubURLProtocol.recordedRequests.isEmpty)
        var isInvalidInput = false
        if case .invalidInput? = thrown as? AppError { isInvalidInput = true }
        #expect(isInvalidInput, "threw \(String(describing: thrown))")
    }

    // MARK: Legitimate values (red-team D, Invariant 4)

    @Test("slug, pair code, UUID, journey id are byte-identical", arguments: [
        "atomic-habits", "deep-work-2", "AB2C3D4E", "3f1c2b9a-4d5e-4f60-8a7b-9c0d1e2f3a4b", "j_habits~x",
    ])
    func legitimateValuesAreByteIdentical(_ value: String) async throws {
        #expect(value.pathSegment == value)
        let url = try await recordedURL(for: Endpoints.getBookState(bookId: value))
        #expect(url.absoluteString == "https://api.chapterflow.test/book/me/books/\(value)/state")
    }

    @Test("Int path values are untouched")
    func intPathValuesAreUntouched() {
        #expect(Endpoints.getChapter(bookId: "atomic-habits", n: 12).path == "/book/books/atomic-habits/chapters/12")
    }

    // MARK: Exhaustiveness (red-team C, Invariant 2)

    /// Every API path literal (`"/book/…"`, `"/auth/…"`, or any `path: "/…"`) under
    /// Packages/*/Sources interpolates only `<value>.pathSegment` or an `Int`
    /// (`chapterNumber`, `n`, `chapterN`). File-system `appending(path:)` and
    /// comments are not API paths. The scan refuses to pass vacuously.
    @Test("no API path literal under Packages/*/Sources interpolates a raw value")
    func sourceScanFindsNoRawInterpolation() throws {
        var packages = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { packages.deleteLastPathComponent() } // .../Packages
        let enumerator = try #require(FileManager.default.enumerator(at: packages, includingPropertiesForKeys: nil))
        let intNames: Set<String> = ["chapterNumber", "n", "chapterN", "ticket.chapterNumber"]
        var files = 0
        var literals = 0
        var interpolated = 0
        var offenders: [String] = []
        for case let url as URL in enumerator {
            let path = url.path
            guard path.hasSuffix(".swift"), path.contains("/Sources/"), !path.contains("/.build/") else { continue }
            files += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") { continue }
                if line.contains("appending(path:") { continue }
                guard line.contains("path: \"/") || line.contains("\"/book/") || line.contains("\"/auth/") else { continue }
                literals += 1
                var rest = Substring(line)
                var sawInterpolation = false
                while let open = rest.range(of: "\\(") {
                    let after = rest[open.upperBound...]
                    guard let close = after.firstIndex(of: ")") else {
                        offenders.append("\(url.lastPathComponent):\(index + 1) unterminated interpolation")
                        break
                    }
                    sawInterpolation = true
                    let name = String(after[..<close])
                    if !name.hasSuffix(".pathSegment"), !intNames.contains(name) {
                        offenders.append("\(url.lastPathComponent):\(index + 1) \\(\(name))")
                    }
                    rest = after[after.index(after: close)...]
                }
                if sawInterpolation { interpolated += 1 }
            }
        }
        #expect(files > 100, "scanned only \(files) Swift files: the scan root is wrong")
        #expect(literals >= 80, "found only \(literals) API path literals: the scan matched nothing")
        #expect(interpolated >= 37, "found only \(interpolated) interpolated API path literals")
        #expect(offenders.isEmpty, "\(offenders.count) raw interpolations: \(offenders)")
    }
}
