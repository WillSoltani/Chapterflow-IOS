import CoreGraphics
import Foundation
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

protocol BookArtworkLoading: Sendable {
    func image(for rawURL: String, pixelSize: CGSize) async -> CGImage?
}

/// Reads cover artwork this device ALREADY has, and never fetches.
///
/// Separate from ``BookArtworkLoading`` on purpose. That protocol's `image` is
/// allowed to go to the network, which is right for a shelf a person is looking
/// at and wrong for anything that runs on a schedule nobody asked about — the
/// widget publish (D2-WIDGET-ARTWORK). A caller that must not fetch depends on
/// this narrower contract instead, and `WidgetCoverProducerTests` proves the
/// production conformer keeps it: a miss stays a miss.
protocol CachedBookArtworkReading: Sendable {
    /// The cached cover for `rawURL` decoded to `pixelSize`, or `nil` when this
    /// device has no bytes for it. Never performs I/O beyond local caches.
    func cachedImage(for rawURL: String, pixelSize: CGSize) async -> CGImage?
}

struct BookArtworkURL: Hashable, Sendable {
    let url: URL

    init?(_ rawValue: String) {
        guard var components = URLComponents(string: rawValue),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }

        components.scheme = "https"
        components.host = host
        if components.port == 443 {
            components.port = nil
        }
        if components.path.isEmpty {
            components.path = "/"
        }

        guard let normalizedURL = components.url else { return nil }
        url = normalizedURL
    }
}

actor BookArtworkLoader: BookArtworkLoading {
    static let memoryCapacity = 24 * 1_024 * 1_024
    static let diskCapacity = 128 * 1_024 * 1_024
    static let maximumEncodedResponseSize = 8 * 1_024 * 1_024

    /// The directory, under Caches, that holds the cover cache's disk store
    /// (CL-176). Named, rather than `URLCache`'s anonymous default, so account
    /// erasure can say what it is and ``eraseCachedArtwork()`` can empty it.
    static let diskCacheDirectoryName = "com.chapterflow.book-artwork"

    /// Where the production cover cache keeps its disk store.
    static var diskCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(diskCacheDirectoryName, isDirectory: true)
    }

    /// The cover cache: up to ``memoryCapacity`` in memory and
    /// ``diskCapacity`` on disk, in `directory`. The one way this file builds a
    /// `URLCache`, so no cover is ever stored in an unnamed location.
    static func makeCache(directory: URL = diskCacheDirectory) -> URLCache {
        URLCache(memoryCapacity: memoryCapacity, diskCapacity: diskCapacity, directory: directory)
    }

    /// Ceiling on decoded thumbnails held in memory.
    ///
    /// Derived from the shelf geometry this package renders — see
    /// ``DecodedCoverWorkingSet`` — rather than copied from `memoryCapacity`.
    /// The ceiling is enforced by budget **P-2**; ``purge()`` is the release
    /// path that a ceiling alone does not give.
    static let decodedCacheCapacity = DecodedCoverWorkingSet.byteCapacity

    /// The one process-wide loader. Creating it also attaches its release path
    /// — a decoded-image store that lives for the lifetime of the app and
    /// cannot be reclaimed by the system is a leak, not a cache.
    ///
    /// The attachment is enqueued on this actor rather than performed inline,
    /// so there is a window of a few instructions between the first caller
    /// receiving the loader and the observers being live. Nothing is cached in
    /// that window (the first request has not returned yet), so the worst case
    /// is a release signal arriving before there is anything to release.
    static let shared: BookArtworkLoader = {
        let loader = BookArtworkLoader()
        Task { await loader.startObservingReleaseSignals() }
        return loader
    }()

    /// The system telling the app it is short of memory *now*.
    ///
    /// On UIKit platforms this is the real memory warning. Elsewhere — the
    /// macOS lane the package suites run on — it is a package-owned name, so
    /// the release path is exercised by the same test on every lane instead of
    /// being compiled out and never run.
    static let memoryPressureNotification: Notification.Name = {
        #if canImport(UIKit)
        return UIApplication.didReceiveMemoryWarningNotification
        #else
        return Notification.Name("ChapterFlow.BookArtworkLoader.memoryPressure")
        #endif
    }()

    /// The app going to the background.
    ///
    /// A memory warning alone is not enough. Jetsam picks its victim by
    /// resident size and frequently does so without warning anyone, and while
    /// the app is backgrounded not one of these covers is on screen: the whole
    /// decoded store is dead weight at exactly the moment it is being counted
    /// against the process. Backgrounding therefore releases it too. The cost
    /// is one re-decode per cover on the next appearance, served from the
    /// encoded bytes still in `URLCache` — no network, no wrong image, and off
    /// the main actor.
    static let backgroundNotification: Notification.Name = {
        #if canImport(UIKit)
        return UIApplication.didEnterBackgroundNotification
        #else
        return Notification.Name("ChapterFlow.BookArtworkLoader.didEnterBackground")
        #endif
    }()

    /// Every signal that empties the decoded store.
    static var releaseNotifications: [Notification.Name] {
        [memoryPressureNotification, backgroundNotification]
    }

    private struct InFlight: Sendable {
        let id: UUID
        let task: Task<BookArtworkPayload, Error>
    }

    private let cache: URLCache
    private let transport: BookArtworkTransport
    private var inFlight: [BookArtworkURL: InFlight] = [:]
    private var decoded = DecodedThumbnailCache(byteCapacity: BookArtworkLoader.decodedCacheCapacity)
    private var releaseObservers: [any NSObjectProtocol] = []
    /// Bumped by ``eraseCachedArtwork()``: a fetch that began before an erase
    /// never stores its bytes after it.
    private var eraseGeneration = 0
    private var releaseCenter: NotificationCenter?

    init(configuration: URLSessionConfiguration? = nil) {
        let resolvedConfiguration = configuration ?? Self.makeConfiguration()
        let resolvedCache = resolvedConfiguration.urlCache ?? Self.makeCache()
        resolvedConfiguration.urlCache = resolvedCache
        cache = resolvedCache
        transport = BookArtworkTransport(
            configuration: resolvedConfiguration,
            maximumResponseSize: Self.maximumEncodedResponseSize
        )
    }

    func image(for rawURL: String, pixelSize: CGSize) async -> CGImage? {
        guard let artworkURL = BookArtworkURL(rawURL),
              pixelSize.width > 0,
              pixelSize.height > 0 else {
            return nil
        }

        let request = Self.makeRequest(for: artworkURL.url)
        let thumbnailKey = DecodedThumbnailKey(url: artworkURL, pixelSize: pixelSize)

        // A shelf recycles cover views constantly, and every reappearance asks
        // for the SAME url at the SAME size. Holding only the encoded bytes made
        // each of those repeats pay a full decode + resample — measured at
        // 6.2 ms for a 177 KB cover, which is most of a 120 Hz frame and all of
        // the scroll cost. The already-decoded thumbnail is the answer to that
        // exact question, so it is what gets kept (WP-PERF-01).
        if let image = decoded.value(for: thumbnailKey) {
            return image
        }

        if let cachedResponse = cache.cachedResponse(for: request) {
            if let image = Self.downsample(cachedResponse.data, to: pixelSize) {
                decoded.insert(image, for: thumbnailKey)
                return image
            }
            cache.removeCachedResponse(for: request)
        }

        let generation = eraseGeneration
        let flight: InFlight
        if let existing = inFlight[artworkURL] {
            flight = existing
        } else {
            let task = Task { [transport] in
                try await transport.payload(for: request)
            }
            flight = InFlight(id: UUID(), task: task)
            inFlight[artworkURL] = flight
        }

        do {
            let payload = try await flight.task.value
            if inFlight[artworkURL]?.id == flight.id {
                inFlight[artworkURL] = nil
            }
            try Task.checkCancellation()
            // An erase ran while this fetch was out: nothing it fetched is kept.
            guard generation == eraseGeneration else { return nil }

            guard let image = Self.downsample(payload.data, to: pixelSize) else {
                return nil
            }
            decoded.insert(image, for: thumbnailKey)

            cache.storeCachedResponse(
                CachedURLResponse(
                    response: payload.response,
                    data: payload.data,
                    storagePolicy: .allowed
                ),
                for: request
            )
            return image
        } catch {
            if inFlight[artworkURL]?.id == flight.id,
               flight.task.isCancelled || !Task.isCancelled {
                inFlight[artworkURL] = nil
            }
            return nil
        }
    }

    /// The cover this loader ALREADY holds bytes for, decoded to `pixelSize`.
    ///
    /// `nil` on every miss — an unusable URL, nothing in the encoded cache,
    /// bytes that will not decode. **Never fetches**, which is the whole
    /// difference from ``image(for:pixelSize:)``: this is what the widget
    /// publish calls, and a widget's cover is reuse of an asset the app already
    /// has or it is the generated placeholder (D2-WIDGET-ARTWORK).
    ///
    /// A hit is NOT inserted into the decoded store. That store is sized for
    /// the covers on screen (``DecodedCoverWorkingSet``); a widget-sized
    /// thumbnail nothing is rendering would evict one that is. The cost of
    /// leaving it out is one decode per publish, off the main actor, minutes
    /// apart — and it keeps budget P-2's working set the thing it was derived
    /// from.
    func cachedImage(for rawURL: String, pixelSize: CGSize) -> CGImage? {
        guard let artworkURL = BookArtworkURL(rawURL),
              pixelSize.width > 0,
              pixelSize.height > 0 else {
            return nil
        }
        // The already-decoded thumbnail, when some on-screen cover happens to
        // want exactly these bounds. Reading it is free and cannot be stale:
        // the key carries the URL and the size.
        if let image = decoded.value(for: DecodedThumbnailKey(url: artworkURL, pixelSize: pixelSize)) {
            return image
        }
        guard let cached = cache.cachedResponse(
            for: Self.makeRequest(for: artworkURL.url)
        ) else {
            return nil
        }
        return Self.downsample(cached.data, to: pixelSize)
    }

    // MARK: - Release path

    /// Releases every decoded thumbnail this loader is holding.
    ///
    /// The encoded bodies stay in `URLCache`, whose memory portion the system
    /// evicts on its own; the decoded pixels are the part it cannot reach. A
    /// purge therefore costs a re-decode of whatever is asked for next — the
    /// work a cache miss always owed — and never a wrong or missing image.
    ///
    /// This store holds the only reference it has to each `CGImage`, so
    /// emptying it frees the pixel buffers rather than merely uncounting them.
    /// `PerfBudgetMemoryTests` proves that with images whose backing buffer
    /// reports its own deallocation; a byte counter returning to zero looks
    /// identical whether the memory went or not.
    func purge() {
        decoded.removeAll()
    }

    // MARK: - Erase (CL-176)

    /// Erases every cover this loader has cached: each stored response and its
    /// body on disk, the decoded thumbnails, and any fetch still out, which
    /// then stores nothing.
    ///
    /// Afterwards no cached response remains, and the only files left under
    /// ``diskCacheDirectory`` are `URLCache`'s own SQLite index (`Cache.db`,
    /// `-wal`, `-shm`) holding no response row. Those stay because this live
    /// `URLCache` keeps its connection open, and unlinking a database under a
    /// live connection is the corruption path (see
    /// `AccountErasureExclusion.appGroupSharedAppStore`).
    ///
    /// For the account erasure's `AccountLocalStore` entry, a later-wave
    /// follow-up (the enumeration lives in `AccountErasure.swift`).
    func eraseCachedArtwork() async {
        eraseGeneration += 1
        for flight in inFlight.values { flight.task.cancel() }
        inFlight.removeAll()
        decoded.removeAll()
        // `URLCache` applies a removal asynchronously, and a write still
        // pending when it lands survives it: measured on macOS, one
        // `removeAllCachedResponses()` straight after a store left every
        // response readable. A second pass once those writes have landed
        // removes them. URLCache gives no completion signal, so this is the
        // bounded wait, not a proof (see `BookArtworkCacheLocationTests`).
        cache.removeAllCachedResponses()
        await Self.settle(for: .milliseconds(100))
        cache.removeAllCachedResponses()
    }

    /// Waits `duration` whatever the caller's cancellation: an erasure that
    /// was asked for finishes.
    private static func settle(for duration: Duration) async {
        let (seconds, attoseconds) = duration.components
        let interval = Double(seconds) + Double(attoseconds) / 1e18
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + interval) { continuation.resume() }
        }
    }

    /// Starts releasing the decoded store when the system reports memory
    /// pressure, and when the app goes to the background.
    /// Idempotent: a second call keeps the first registration.
    func startObservingReleaseSignals(center: NotificationCenter = .default) {
        guard releaseObservers.isEmpty else { return }
        releaseCenter = center
        releaseObservers = Self.releaseNotifications.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                Task { await self.purge() }
            }
        }
    }

    /// Stops observing. The shared loader never does; a loader owned by a test
    /// or a preview does, so its registration does not outlive it.
    func stopObservingReleaseSignals() {
        let center = releaseCenter ?? .default
        for observer in releaseObservers {
            center.removeObserver(observer)
        }
        releaseObservers = []
        releaseCenter = nil
    }

    /// Decoded bytes currently held. Read by the memory budget suite.
    var decodedByteCount: Int { decoded.byteCount }

    /// Decoded thumbnails currently held. Read by the memory budget suite.
    var decodedCount: Int { decoded.count }

    var isObservingReleaseSignals: Bool {
        releaseObservers.count == Self.releaseNotifications.count
    }

    static func makeConfiguration(
        cache: URLCache? = nil,
        directory: URL = diskCacheDirectory,
        protocolClasses: [AnyClass]? = nil
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = cache ?? makeCache(directory: directory)
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.httpAdditionalHeaders = ["Accept": "image/*"]
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 45
        var resolvedProtocolClasses = protocolClasses
        #if DEBUG
        if resolvedProtocolClasses == nil,
           ProcessInfo.processInfo.environment["CF_STUB_SERVER"] == "1",
           let stubProtocolClass = NSClassFromString("CFStubURLProtocol") {
            // Global URLProtocol registration does not propagate to newly
            // constructed URLSession instances on current Foundation releases.
            resolvedProtocolClasses = [stubProtocolClass]
        }
        #endif
        if let resolvedProtocolClasses {
            configuration.protocolClasses = resolvedProtocolClasses
        }
        return configuration
    }

    private static func makeRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .returnCacheDataElseLoad
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        return request
    }

    private static func downsample(_ data: Data, to pixelSize: CGSize) -> CGImage? {
        guard !data.isEmpty,
              data.count <= maximumEncodedResponseSize,
              let source = CGImageSourceCreateWithData(
                  data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        let maximumPixelDimension = max(1, Int(ceil(max(pixelSize.width, pixelSize.height))))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private struct BookArtworkPayload: Sendable {
    let data: Data
    let response: HTTPURLResponse
}

private enum BookArtworkTransportError: Error {
    case invalidResponse
    case responseTooLarge
    case unacceptableStatus
    case unsafeRedirect
}

private final class BookArtworkTransport: NSObject, @unchecked Sendable {
    private let delegate: BookArtworkSessionDelegate
    private let session: URLSession

    init(configuration: URLSessionConfiguration, maximumResponseSize: Int) {
        let delegate = BookArtworkSessionDelegate(maximumResponseSize: maximumResponseSize)
        self.delegate = delegate
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        super.init()
    }

    func payload(for request: URLRequest) async throws -> BookArtworkPayload {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.register(task, continuation: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

private final class BookArtworkSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Pending {
        var data = Data()
        var response: HTTPURLResponse?
        let continuation: CheckedContinuation<BookArtworkPayload, Error>
    }

    /// All access to `pending` is serialized by `lock`; continuations are removed
    /// exactly once and resumed only after the lock has been released.
    private let lock = NSLock()
    private let maximumResponseSize: Int
    private var pending: [Int: Pending] = [:]

    init(maximumResponseSize: Int) {
        self.maximumResponseSize = maximumResponseSize
    }

    func register(
        _ task: URLSessionDataTask,
        continuation: CheckedContinuation<BookArtworkPayload, Error>
    ) {
        lock.withLock {
            pending[task.taskIdentifier] = Pending(continuation: continuation)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let finalURL = httpResponse.url,
              BookArtworkURL(finalURL.absoluteString) != nil else {
            finish(
                taskIdentifier: dataTask.taskIdentifier,
                result: .failure(
                    (response as? HTTPURLResponse).map { _ in
                        BookArtworkTransportError.unacceptableStatus
                    } ?? BookArtworkTransportError.invalidResponse
                )
            )
            completionHandler(.cancel)
            return
        }

        if httpResponse.expectedContentLength > Int64(maximumResponseSize) {
            finish(
                taskIdentifier: dataTask.taskIdentifier,
                result: .failure(BookArtworkTransportError.responseTooLarge)
            )
            completionHandler(.cancel)
            return
        }

        lock.withLock {
            pending[dataTask.taskIdentifier]?.response = httpResponse
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var failure: Pending?
        lock.withLock {
            guard var value = pending[dataTask.taskIdentifier] else { return }
            guard value.data.count <= maximumResponseSize - data.count else {
                failure = pending.removeValue(forKey: dataTask.taskIdentifier)
                return
            }
            value.data.append(data)
            pending[dataTask.taskIdentifier] = value
        }

        if let failure {
            failure.continuation.resume(throwing: BookArtworkTransportError.responseTooLarge)
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let value = lock.withLock {
            pending.removeValue(forKey: task.taskIdentifier)
        }
        guard let value else { return }

        if let error {
            value.continuation.resume(throwing: error)
        } else if let response = value.response {
            value.continuation.resume(returning: BookArtworkPayload(data: value.data, response: response))
        } else {
            value.continuation.resume(throwing: BookArtworkTransportError.invalidResponse)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let rawURL = request.url?.absoluteString,
              BookArtworkURL(rawURL) != nil else {
            finish(
                taskIdentifier: task.taskIdentifier,
                result: .failure(BookArtworkTransportError.unsafeRedirect)
            )
            completionHandler(nil)
            return
        }

        var sanitizedRequest = request
        sanitizedRequest.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitizedRequest.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(sanitizedRequest)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        willCacheResponse proposedResponse: CachedURLResponse,
        completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    private func finish(taskIdentifier: Int, result: Result<BookArtworkPayload, Error>) {
        let value = lock.withLock {
            pending.removeValue(forKey: taskIdentifier)
        }
        guard let value else { return }

        switch result {
        case .success(let payload):
            value.continuation.resume(returning: payload)
        case .failure(let error):
            value.continuation.resume(throwing: error)
        }
    }
}

// MARK: - Cached-only reads

extension BookArtworkLoader: CachedBookArtworkReading {}
