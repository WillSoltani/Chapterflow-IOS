import Foundation

/// The head of a media response: everything the loader needs to decide whether
/// to read the body at all.
public struct RichMediaResponseHead: Sendable, Equatable {
    public let statusCode: Int
    public let mimeType: String?
    /// Declared body length, or a negative value when the server did not say.
    public let expectedContentLength: Int64

    public init(statusCode: Int, mimeType: String?, expectedContentLength: Int64) {
        self.statusCode = statusCode
        self.mimeType = mimeType
        self.expectedContentLength = expectedContentLength
    }
}

/// A response head plus a body the caller starts only if it wants it.
///
/// `body` is a factory, not a live stream, so a head that already breaks a bound
/// (wrong status, wrong media type, declared length over budget) is refused
/// **without a single body byte being read**. `close` releases the transfer
/// either way.
public struct RichMediaByteStream: Sendable {
    public let head: RichMediaResponseHead
    public let body: @Sendable () -> AsyncThrowingStream<Data, any Error>
    public let close: @Sendable () -> Void

    public init(
        head: RichMediaResponseHead,
        body: @escaping @Sendable () -> AsyncThrowingStream<Data, any Error>,
        close: @escaping @Sendable () -> Void = {}
    ) {
        self.head = head
        self.body = body
        self.close = close
    }
}

/// Opens a bounded byte stream for a media request.
///
/// The seam exists so the bounds can be tested at their edges without a network:
/// `RichMediaTransport` is the shipping `URLSession` implementation, and tests
/// substitute a scripted source. No test in this package performs a network call.
public protocol RichMediaByteSource: Sendable {
    func open(_ request: URLRequest) async throws -> RichMediaByteStream
}

/// Fetches rich-notification media inside explicit size, time, privacy and
/// memory bounds, and returns a **named refusal** rather than a partial result
/// when any bound is hit.
///
/// Ordering matters, and is the point of the type:
///
/// 1. **Privacy first.** The URL is vetted before a socket is opened, so a
///    payload naming a third-party host never causes a request at all — and the
///    transport re-applies the same policy to every redirect hop, so no host the
///    allow-list refuses is contacted either.
/// 2. **Declared size before body.** A `Content-Length` above budget refuses the
///    fetch before one body byte is buffered.
/// 3. **Actual size while streaming.** Servers omit or lie about
///    `Content-Length`; the running total is checked on every chunk and the
///    stream is abandoned at the limit — the loader never holds more than
///    `maxByteCount` plus one chunk. The *producer* is bounded too
///    (`RichMediaTransport.boundedChunks`), so an unbounded response cannot pile
///    up in the stream's buffer behind the loader's ceiling.
/// 4. **Decode ceiling before the decoder.** Dimensions are read from the
///    image's own header, so a small file that decodes to hundreds of megabytes
///    is refused before the system ever sees it.
/// 5. **Wall clock throughout.** The deadline is measured on an injected clock
///    and re-checked at the head and at every chunk.
///
/// Cancellation is distinct from failure: `.cancelled` means the service
/// extension's time expired or work was torn down, and the caller must still
/// deliver the plain notification.
public struct BoundedRichMediaLoader: Sendable {

    public let budget: RichMediaBudget
    private let source: any RichMediaByteSource
    private let now: @Sendable () -> Date

    public init(
        budget: RichMediaBudget = .standard,
        source: any RichMediaByteSource,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.budget = budget
        self.source = source
        self.now = now
    }

    /// Fetches the media described by `preparation`, or returns the refusal that
    /// stopped it. Never throws: the caller always has a notification to deliver.
    public func load(_ preparation: AttachmentPreparation) async -> RichMediaOutcome {
        if let refusal = RichMediaURLPolicy.refusal(for: preparation.sourceURL, budget: budget) {
            return .refused(refusal)
        }
        if Task.isCancelled { return .refused(.cancelled) }

        let start = now()
        let request = RichMediaTransport.makeRequest(url: preparation.sourceURL, budget: budget)

        let stream: RichMediaByteStream
        do {
            stream = try await source.open(request)
        } catch let refusal as RichMediaRefusal {
            // The source refused by name — e.g. it was redirected off the
            // allow-list — so report that bound rather than a generic failure.
            return .refused(refusal)
        } catch is CancellationError {
            return .refused(.cancelled)
        } catch {
            return .refused(Task.isCancelled ? .cancelled : .transportFailure)
        }

        // Releases the transfer on every path, including a head-only refusal.
        defer { stream.close() }

        if let refusal = headRefusal(stream.head, start: start) {
            return .refused(refusal)
        }
        return await readBody(stream, start: start)
    }

    // MARK: - Head

    private func headRefusal(_ head: RichMediaResponseHead, start: Date) -> RichMediaRefusal? {
        if Task.isCancelled { return .cancelled }
        if hasExpired(since: start) { return .deadlineExceeded }
        guard (200..<300).contains(head.statusCode) else { return .httpStatusNotOK }
        guard budget.allowsMIMEType(head.mimeType) else { return .unsupportedMediaType }
        // A declared length above budget is refused before any body byte is read.
        if head.expectedContentLength > Int64(budget.maxByteCount) { return .declaredSizeOverBudget }
        return nil
    }

    // MARK: - Body

    private func readBody(_ stream: RichMediaByteStream, start: Date) async -> RichMediaOutcome {
        var received = Data()
        received.reserveCapacity(min(budget.maxByteCount, 64 * 1024))

        do {
            for try await chunk in stream.body() {
                if Task.isCancelled { return .refused(.cancelled) }
                if hasExpired(since: start) { return .refused(.deadlineExceeded) }
                received.append(chunk)
                // Abandon the stream at the limit: nothing beyond budget is kept.
                if received.count > budget.maxByteCount { return .refused(.bodySizeOverBudget) }
            }
        } catch is CancellationError {
            return .refused(.cancelled)
        } catch {
            return .refused(Task.isCancelled ? .cancelled : .transportFailure)
        }

        if Task.isCancelled { return .refused(.cancelled) }
        if hasExpired(since: start) { return .refused(.deadlineExceeded) }
        return measure(received, declaredMIMEType: stream.head.mimeType)
    }

    // MARK: - Measurement

    private func measure(_ data: Data, declaredMIMEType: String?) -> RichMediaOutcome {
        guard !data.isEmpty else { return .refused(.emptyBody) }
        guard let header = ImageHeaderInspector.inspect(data) else {
            return .refused(.unsupportedMediaType)
        }
        // The bytes must be the type the response claimed; the app never states
        // a media type it has not measured.
        if let declared = RichMediaBudget.normalizedMIMEType(declaredMIMEType),
           declared != header.format.mimeType {
            return .refused(.declaredTypeMismatch)
        }
        guard header.estimatedDecodedByteCount <= budget.maxDecodedByteCount else {
            return .refused(.decodedSizeOverBudget)
        }
        return .fetched(
            RichMediaAsset(
                data: data,
                format: header.format,
                pixelWidth: header.pixelWidth,
                pixelHeight: header.pixelHeight
            )
        )
    }

    private func hasExpired(since start: Date) -> Bool {
        now().timeIntervalSince(start) > budget.deadline
    }
}
