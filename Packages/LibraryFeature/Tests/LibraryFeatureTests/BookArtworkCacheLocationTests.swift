import CoreGraphics
import Foundation
import Testing
@testable import LibraryFeature

/// CL-176 (invariant 31): the cover `URLCache` keeps its disk store in a named
/// directory `BookArtworkLoader` owns, and an erase leaves no cached response
/// and no response body under it.
@Suite("Book artwork cache location and erase")
struct BookArtworkCacheLocationTests {

    @Test("the disk cache lives in its named directory, and erase empties it")
    func diskCacheLivesInItsNamedDirectoryAndEraseEmptiesIt() async throws {
        // The production location: a named directory under Caches.
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        #expect(BookArtworkLoader.diskCacheDirectory.standardizedFileURL.path
            == caches.appendingPathComponent("com.chapterflow.book-artwork").standardizedFileURL.path)

        // Both construction sites put the store where they are told.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cf-artwork-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = BookArtworkLoader.makeConfiguration(directory: directory)
        let cache = try #require(configuration.urlCache)
        let loader = BookArtworkLoader(configuration: configuration)

        let requests = (0..<3).map { index in
            URLRequest(url: URL(string: "https://app.chapterflow.ca/covers/book-\(index).jpg")!)
        }
        for (index, request) in requests.enumerated() {
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "max-age=3600", "Content-Type": "image/jpeg"]
            ))
            // Large enough that URLCache keeps the body as its own file.
            let body = Data(repeating: UInt8(index + 1), count: 64 * 1_024)
            cache.storeCachedResponse(CachedURLResponse(response: response, data: body), for: request)
        }
        #expect(await Self.eventually { Self.files(in: directory).contains { $0.hasPrefix("fsCachedData/") } },
                "the cover bodies were not written under the named directory: \(Self.files(in: directory))")
        #expect(requests.allSatisfy { cache.cachedResponse(for: $0) != nil })

        await loader.eraseCachedArtwork()

        // Read once, straight after the erase returns: a read racing a removal
        // can itself repopulate URLCache's memory tier, so polling would hide
        // a single-pass erase rather than catch it.
        #expect(requests.allSatisfy { cache.cachedResponse(for: $0) == nil }, "a cached response survived the erase")
        #expect(await Self.eventually { !Self.files(in: directory).contains { $0.hasPrefix("fsCachedData") } },
                "response bodies survived the erase: \(Self.files(in: directory))")
        // What may stay is the live connection's own (now empty) SQLite index.
        let left = Set(Self.files(in: directory))
        #expect(left.isSubset(of: ["Cache.db", "Cache.db-wal", "Cache.db-shm"]), "left after erase: \(left)")
    }

    /// A fetch that finished just before an erase resumes on the loader after it
    /// (the erase clears, then waits): what it brought back must not repopulate
    /// the cache the erase just emptied. A fetch that began after the erase keeps
    /// its cover as usual.
    @Test("a fetch begun before an erase keeps nothing it brought back; one begun after it does")
    func fetchBegunBeforeAnEraseKeepsNothing() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cf-artwork-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = BookArtworkLoader(configuration: BookArtworkLoader.makeConfiguration(directory: directory))
        let raw = "https://app.chapterflow.ca/covers/book-erase.jpg"
        let url = try #require(BookArtworkURL(raw))
        let pixelSize = CGSize(width: 40, height: 56)
        let response = try #require(HTTPURLResponse(
            url: url.url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/jpeg"]
        ))
        let payload = BookArtworkPayload(data: makeCoverJPEG(width: 80, height: 112), response: response)
        let key = DecodedThumbnailKey(url: url, pixelSize: pixelSize)

        let begunBeforeErase = await loader.eraseGeneration
        await loader.eraseCachedArtwork()
        #expect(await loader.keep(payload, as: key, pixelSize: pixelSize, fetchedIn: begunBeforeErase) == nil)
        #expect(await loader.cachedImage(for: raw, pixelSize: pixelSize) == nil, "a pre-erase fetch repopulated the cache")

        let begunAfterErase = await loader.eraseGeneration
        #expect(await loader.keep(payload, as: key, pixelSize: pixelSize, fetchedIn: begunAfterErase) != nil)
        #expect(await loader.cachedImage(for: raw, pixelSize: pixelSize) != nil)
    }

    /// The in-memory half of the erase: a cover decoded before it is a miss after it.
    @Test("an erase drops every decoded thumbnail: a cover decoded before it is not served after it")
    func eraseDropsDecodedThumbnails() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cf-artwork-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = BookArtworkLoader(configuration: BookArtworkLoader.makeConfiguration(directory: directory))
        let raw = "https://app.chapterflow.ca/covers/book-decoded.jpg"
        let url = try #require(BookArtworkURL(raw))
        let pixelSize = CGSize(width: 40, height: 56)
        let response = try #require(HTTPURLResponse(
            url: url.url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/jpeg"]
        ))
        let payload = BookArtworkPayload(data: makeCoverJPEG(width: 80, height: 112), response: response)
        let generation = await loader.eraseGeneration
        #expect(await loader.keep(payload, as: DecodedThumbnailKey(url: url, pixelSize: pixelSize), pixelSize: pixelSize, fetchedIn: generation) != nil)
        #expect(await loader.decodedCount == 1)

        await loader.eraseCachedArtwork()

        #expect(await loader.decodedCount == 0, "a decoded thumbnail survived the erase")
        #expect(await loader.cachedImage(for: raw, pixelSize: pixelSize) == nil, "a cover decoded before the erase is still served")
    }

    /// The fetches-still-out half: the erase cancels a fetch begun before it and
    /// forgets it, so a request made after the erase sends its own fetch rather
    /// than joining that one and keeping what it brings back.
    @Test("an erase stops the fetches still out: a request after it never joins one and keeps only its own cover")
    func eraseStopsFetchesStillOut() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cf-artwork-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let loader = BookArtworkLoader(configuration: BookArtworkLoader.makeConfiguration(
            directory: directory, protocolClasses: [EraseRaceURLProtocol.self]
        ))
        let raw = "https://app.chapterflow.ca/covers/book-erase-race.jpg"
        let pixelSize = CGSize(width: 40, height: 56)
        let state = EraseRaceURLProtocol.state

        let begunBeforeErase = Task { await loader.image(for: raw, pixelSize: pixelSize) }
        let firstArrived = await Self.eventually { state.arrivalCount == 1 }
        await loader.eraseCachedArtwork()
        let begunAfterErase = Task { await loader.image(for: raw, pixelSize: pixelSize) }
        // Bounded waits, so a request that joined the old fetch cannot hang the test.
        let sentItsOwnRequest = await Self.eventually { state.arrivalCount >= 2 }
        let firstWasStopped = await Self.eventually { state.wasStopped(arrival: 1) }
        await state.firstRelease.open()
        let before = await begunBeforeErase.value
        let after = await begunAfterErase.value

        #expect(firstArrived)
        #expect(sentItsOwnRequest, "a request after the erase joined the fetch begun before it")
        #expect(firstWasStopped, "the erase left the fetch begun before it running")
        #expect(before == nil)
        let image = try #require(after)
        #expect(image.width > image.height, "the request after the erase kept the portrait cover fetched before it")
        let held = try #require(await loader.cachedImage(for: raw, pixelSize: pixelSize))
        #expect(held.width > held.height, "the cache holds the cover a fetch begun before the erase brought back")
    }

    @Test("no URLCache in the loader is built without a directory")
    func everyCoverCacheNamesItsDirectory() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/LibraryFeature/Artwork/BookArtworkLoader.swift"),
            encoding: .utf8
        )
        let constructions = source.components(separatedBy: "URLCache(").dropFirst()
        #expect(constructions.count == 1, "one construction site: makeCache(directory:)")
        #expect(constructions.allSatisfy { $0.prefix(120).contains("directory:") })
    }

    // MARK: - Helpers

    /// Paths under `directory`, relative to it; directories end without a slash.
    private static func files(in directory: URL) -> [String] {
        let root = directory.resolvingSymlinksInPath().path
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var paths: [String] = []
        while let url = enumerator.nextObject() as? URL {
            let path = url.resolvingSymlinksInPath().path
            paths.append(path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path)
        }
        return paths.sorted()
    }

    private static func eventually(
        within timeout: Duration = .seconds(10),
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}

// MARK: - Erase race stub

/// Serves `eraseStopsFetchesStillOut`, its only user: the first request waits
/// until the test releases it and then answers a portrait cover; every later
/// request answers a landscape cover at once. It records which requests the
/// session stopped.
private final class EraseRaceURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = EraseRaceState()

    private let lock = NSLock()
    private var arrival = 0
    private var response: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let arrival = Self.state.arrive()
        lock.withLock { self.arrival = arrival }
        let responder = EraseRaceResponder(owner: self, request: request, arrival: arrival)
        let task = Task { await responder.run() }
        lock.withLock { response = task }
    }

    override func stopLoading() {
        let (arrival, task) = lock.withLock { (self.arrival, response) }
        Self.state.markStopped(arrival: arrival)
        task?.cancel()
    }
}

/// Answers one request for `EraseRaceURLProtocol`, off the loading thread.
private final class EraseRaceResponder: @unchecked Sendable {
    private let owner: EraseRaceURLProtocol
    private let request: URLRequest
    private let arrival: Int

    init(owner: EraseRaceURLProtocol, request: URLRequest, arrival: Int) {
        self.owner = owner
        self.request = request
        self.arrival = arrival
    }

    func run() async {
        if arrival == 1 { await EraseRaceURLProtocol.state.firstRelease.wait() }
        guard !Task.isCancelled, let url = request.url, let http = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/jpeg"]
        ) else { return }
        let body = arrival == 1 ? makeCoverJPEG(width: 80, height: 112) : makeCoverJPEG(width: 112, height: 80)
        owner.client?.urlProtocol(owner, didReceive: http, cacheStoragePolicy: .notAllowed)
        owner.client?.urlProtocol(owner, didLoad: body)
        owner.client?.urlProtocolDidFinishLoading(owner)
    }
}

private final class EraseRaceState: @unchecked Sendable {
    let firstRelease = EraseRaceGate()
    private let lock = NSLock()
    private var arrivals = 0
    private var stopped: Set<Int> = []

    var arrivalCount: Int { lock.withLock { arrivals } }

    func arrive() -> Int {
        lock.withLock {
            arrivals += 1
            return arrivals
        }
    }

    func markStopped(arrival: Int) {
        _ = lock.withLock { stopped.insert(arrival) }
    }

    func wasStopped(arrival: Int) -> Bool {
        lock.withLock { stopped.contains(arrival) }
    }
}

private actor EraseRaceGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
