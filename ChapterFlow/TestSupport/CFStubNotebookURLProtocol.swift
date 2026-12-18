#if DEBUG
import Foundation
import Synchronization

/// The hermetic `/book/me/notebook` collection route for XCUITests (W3-NOTEBOOK).
///
/// Registered after ``CFStubURLProtocol`` (under the same `CF_STUB_SERVER=1`
/// gate), so `URLProtocol` consults it first; ``canInit(with:)`` claims ONLY the
/// notebook collection path, and every other request falls through to the
/// fixture table unchanged. Without it the table answers 404 to every notebook
/// write, which the app correctly holds as a failed row — so a journey could
/// never see a note, bookmark or highlight confirmed.
///
/// It serves the W1-BE-NOTEBOOK shapes only (BACKEND e37a8b2,
/// `app/app/api/book/me/notebook/route.ts` + `_lib/notebook-entries-core.ts`,
/// registry ids `notebook.get` / `.post` / `.patch` / `.delete`), held in memory
/// for the life of the app process:
///  • GET → `{ entries, items, totalCount, nextCursor: null, hasMore: false }`;
///    captures only with `include=captures`.
///  • POST → 201 `{ entry }`: `highlight` (integer `chapterNumber`), `note`
///    (integer or null), `bookmark` (integer; a repeat for the same chapter is
///    200 with the stored entry), `capture` (`capture:<captureId>`; a repeat is
///    200). Anything else 400 `unsupported_type`; a missing chapter 400
///    `invalid_input`.
///  • PATCH → 200 `{ entry }`: `{ id: "note:<uuid>", content, tags }`, or the
///    highlight body `{ highlightId, color|snippet|anchor }`. A `bookmark:` or
///    `capture:` id is 400 `unsupported_update`; a derived id 409
///    `entry_read_only`; an unknown id 404 `not_found`.
///  • DELETE `?id=` (a bare highlight id or a verbatim first-class id) → 200
///    `{ deleted: true }`; an unknown id 404.
@objc(CFStubNotebookURLProtocol)
nonisolated final class CFStubNotebookURLProtocol: URLProtocol {

    static let path = "/book/me/notebook"

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.path == path
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        let body = Self.bodyData(of: request)
        let (status, answer) = Self.store.withLock { entries in
            var notebook = Notebook(entries: entries)
            defer { entries = notebook.entries }
            return notebook.answer(method: method, query: query, body: body)
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: status, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession moves a request's body into `httpBodyStream`.
    private static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }

    /// The process-lifetime notebook, only ever touched inside the mutex.
    private static let store = Mutex<[[String: Any]]>([])

    /// One request's view of the notebook: the mutex hands it the entries and
    /// takes them back when the answer is built.
    private struct Notebook {
        var entries: [[String: Any]]

        mutating func answer(method: String, query: [URLQueryItem], body: Data) -> (Int, Data) {
            let input = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            switch method {
            case "GET":
                let withCaptures = query.contains { $0.name == "include" && $0.value == "captures" }
                let listed = entries.filter { withCaptures || $0["type"] as? String != "capture" }
                return ok(["entries": listed, "items": listed, "totalCount": listed.count,
                           "nextCursor": NSNull(), "hasMore": false])
            case "POST": return create(input)
            case "PATCH": return update(input)
            case "DELETE": return delete(id: query.first { $0.name == "id" }?.value ?? "")
            default: return error(405, "method_not_allowed")
            }
        }

        private mutating func create(_ input: [String: Any]) -> (Int, Data) {
            let type = input["type"] as? String ?? "highlight"
            let chapter = input["chapterNumber"] as? Int
            let now = ISO8601DateFormatter().string(from: Date())
            var entry: [String: Any] = [
                "type": type, "bookId": input["bookId"] ?? NSNull(), "bookTitle": input["bookTitle"] ?? NSNull(),
                "chapterNumber": chapter.map { $0 as Any } ?? NSNull(), "chapterTitle": input["chapterTitle"] ?? NSNull(),
                "tags": input["tags"] ?? [], "createdAt": now, "updatedAt": now, "mutable": true,
            ]
            for key in ["snippet", "color", "anchor"] where input[key] != nil { entry[key] = input[key] }
            switch type {
            case "highlight", "bookmark":
                guard chapter != nil else { return error(400, "invalid_input") }
                if type == "bookmark", let held = entries.first(where: {
                    $0["type"] as? String == "bookmark" && $0["bookId"] as? String == input["bookId"] as? String
                        && $0["chapterNumber"] as? Int == chapter
                }) {
                    return ok(["entry": held])
                }
                entry["id"] = "\(type):\(UUID().uuidString.lowercased())"
                entry["content"] = input["snippet"] ?? ""
            case "note":
                guard input["content"] is String else { return error(400, "invalid_input") }
                entry["id"] = "note:\(UUID().uuidString.lowercased())"
                entry["content"] = input["content"]
            case "capture":
                guard let captureId = input["captureId"] as? String else { return error(400, "invalid_input") }
                if let held = entries.first(where: { $0["id"] as? String == "capture:\(captureId)" }) {
                    return ok(["entry": held])
                }
                entry["id"] = "capture:\(captureId)"
                for key in ["kind", "content", "userNote", "sourceTitle", "sourceURL", "capturedAt"] {
                    entry[key] = input[key] ?? NSNull()
                }
                entry["bookId"] = NSNull()
                entry["chapterNumber"] = NSNull()
            default:
                return error(400, "unsupported_type")
            }
            entries.append(entry)
            return (201, json(["entry": entry]))
        }

        private mutating func update(_ input: [String: Any]) -> (Int, Data) {
            if let id = input["id"] as? String {
                if id.hasPrefix("bookmark:") || id.hasPrefix("capture:") { return error(400, "unsupported_update") }
                guard id.hasPrefix("note:"), !id.dropFirst(5).contains(":") else { return error(409, "entry_read_only") }
                guard let index = entries.firstIndex(where: { $0["id"] as? String == id }) else {
                    return error(404, "not_found")
                }
                if let content = input["content"] { entries[index]["content"] = content }
                if let tags = input["tags"] { entries[index]["tags"] = tags }
                entries[index]["updatedAt"] = ISO8601DateFormatter().string(from: Date())
                return ok(["entry": entries[index]])
            }
            guard let bare = input["highlightId"] as? String,
                  let index = entries.firstIndex(where: { $0["id"] as? String == "highlight:\(bare)" }) else {
                return error(404, "not_found")
            }
            for key in ["color", "snippet", "anchor"] where input[key] != nil { entries[index][key] = input[key] }
            return ok(["entry": entries[index]])
        }

        private mutating func delete(id: String) -> (Int, Data) {
            let stored = id.contains(":") ? id : "highlight:\(id)"
            guard let index = entries.firstIndex(where: { $0["id"] as? String == stored }) else {
                return error(404, "not_found")
            }
            entries.remove(at: index)
            return ok(["deleted": true])
        }

        private func ok(_ object: [String: Any]) -> (Int, Data) { (200, json(object)) }

        private func error(_ status: Int, _ code: String) -> (Int, Data) {
            (status, json(["error": ["code": code, "message": "Stub notebook: \(code)", "requestId": "stub"]]))
        }

        private func json(_ object: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        }
    }
}

/// Not Sendable, said explicitly. Left implicit, the compiler's first Sendable
/// query on this class materialises `URLProtocol`'s unavailable conformance
/// before ``CFStubURLProtocol`` declares its own, and the XCUI support layer
/// then warns at `CFStubURLProtocol.swift:10` (scripts/xcui-concurrency-ratchet.sh,
/// baseline 0). An `@unchecked Sendable` would silence it too, but it is an
/// escape hatch `scripts/concurrency-ratchet.sh` counts; this is not one.
@available(*, unavailable)
extension CFStubNotebookURLProtocol: Sendable {}
#endif
