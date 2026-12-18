import Foundation
@testable import RichNotificationCore

// MARK: - Scripted byte source

/// A `RichMediaByteSource` that replays a scripted response with no network.
///
/// Every test in this suite uses it, so the whole bounded-fetch surface is
/// exercised deterministically and no test can hang on a remote host.
actor ScriptedByteSource: RichMediaByteSource {

    enum Script: Sendable {
        /// Serve a head plus these body chunks in order.
        case respond(head: RichMediaResponseHead, chunks: [Data])
        /// Serve a head, then fail the body stream — proves the body was read.
        case respondThenFailBody(head: RichMediaResponseHead, error: any Error)
        /// Fail before any head is produced.
        case failToOpen(any Error)
        /// Fail the test if `open` is ever called.
        case mustNotBeCalled
    }

    struct WasNotSupposedToBeCalled: Error {}
    struct BodyWasRead: Error {}

    private let script: Script
    private(set) var openCount = 0

    /// Set the instant the loader asks for the body. Lets a test prove that a
    /// head-only refusal never read a body byte.
    let bodyStarted = TestFlag()
    /// Set when the loader releases the transfer.
    let closed = TestFlag()

    init(_ script: Script) {
        self.script = script
    }

    func open(_ request: URLRequest) async throws -> RichMediaByteStream {
        openCount += 1
        switch script {
        case .mustNotBeCalled:
            throw WasNotSupposedToBeCalled()
        case .failToOpen(let error):
            throw error
        case .respond(let head, let chunks):
            return makeStream(head: head, chunks: chunks, failure: nil)
        case .respondThenFailBody(let head, let error):
            return makeStream(head: head, chunks: [], failure: error)
        }
    }

    private func makeStream(
        head: RichMediaResponseHead,
        chunks: [Data],
        failure: (any Error)?
    ) -> RichMediaByteStream {
        let started = bodyStarted
        let closedFlag = closed
        return RichMediaByteStream(
            head: head,
            body: {
                started.set()
                return AsyncThrowingStream { continuation in
                    for chunk in chunks { continuation.yield(chunk) }
                    if let failure {
                        continuation.finish(throwing: failure)
                    } else {
                        continuation.finish()
                    }
                }
            },
            close: { closedFlag.set() }
        )
    }
}

/// A gate a test opens to release work it has already cancelled.
///
/// Lets the cancellation edge be asserted deterministically: the test cancels
/// the task, *then* opens the gate, so the work under test always observes
/// `Task.isCancelled == true` instead of racing the cancel. Opening before
/// waiting is safe — `wait()` returns immediately — and `open()` is called
/// unconditionally, so a waiter can never be stranded and the test fails rather
/// than hangs.
final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// A one-way latch readable from a test after `@Sendable` closures have run.
final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Scripted clock

/// A clock that returns a scripted sequence of offsets from a fixed origin,
/// repeating the final offset once the script is exhausted.
///
/// Lets the wall-clock deadline be asserted at its edge with no sleeping, so the
/// timeout test cannot hang.
final class ScriptedClock: @unchecked Sendable {
    private let lock = NSLock()
    private let origin = Date(timeIntervalSince1970: 1_700_000_000)
    private let offsets: [TimeInterval]
    private var index = 0

    init(offsets: [TimeInterval]) {
        self.offsets = offsets.isEmpty ? [0] : offsets
    }

    var now: @Sendable () -> Date {
        { [self] in
            lock.lock()
            defer { lock.unlock() }
            let offset = offsets[min(index, offsets.count - 1)]
            index += 1
            return origin.addingTimeInterval(offset)
        }
    }
}

// MARK: - Fixtures

enum RichMediaFixtures {

    static let allowedURL = URL(string: "https://cdn.chapterflow.ca/badges/first.png")!

    static func preparation(_ url: URL = allowedURL) -> AttachmentPreparation {
        AttachmentPreparation(sourceURL: url)
    }

    static func head(
        status: Int = 200,
        mimeType: String? = "image/png",
        contentLength: Int64 = -1
    ) -> RichMediaResponseHead {
        RichMediaResponseHead(statusCode: status, mimeType: mimeType, expectedContentLength: contentLength)
    }

    /// A minimal but structurally valid PNG header, padded to `totalBytes`.
    static func png(width: Int, height: Int, totalBytes: Int = 0) -> Data {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes += [0x00, 0x00, 0x00, 0x0D]                     // IHDR length
        bytes += Array("IHDR".utf8)
        bytes += be32(width)
        bytes += be32(height)
        bytes += [0x08, 0x06, 0x00, 0x00, 0x00]               // bit depth, colour type, …
        if totalBytes > bytes.count {
            bytes += [UInt8](repeating: 0x00, count: totalBytes - bytes.count)
        }
        return Data(bytes)
    }

    /// A minimal GIF89a header.
    static func gif(width: Int, height: Int) -> Data {
        var bytes = Array("GIF89a".utf8)
        bytes += le16(width)
        bytes += le16(height)
        bytes += [0x00, 0x00, 0x00]
        return Data(bytes)
    }

    /// A JPEG with an APP0 segment followed by a baseline SOF0 frame header.
    static func jpeg(width: Int, height: Int) -> Data {
        var bytes: [UInt8] = [0xFF, 0xD8]
        bytes += [0xFF, 0xE0, 0x00, 0x10]                     // APP0, length 16
        bytes += Array("JFIF".utf8) + [0x00]
        bytes += [UInt8](repeating: 0x00, count: 9)
        bytes += [0xFF, 0xC0, 0x00, 0x11, 0x08]               // SOF0, length 17, precision 8
        bytes += be16(height)
        bytes += be16(width)
        bytes += [0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01]
        bytes += [0xFF, 0xD9]
        return Data(bytes)
    }

    /// A WebP file in extended (`VP8X`) form, whose canvas size is `width`×`height`.
    static func webpVP8X(width: Int, height: Int) -> Data {
        var bytes = Array("RIFF".utf8)
        bytes += [0x00, 0x00, 0x00, 0x00]
        bytes += Array("WEBP".utf8)
        bytes += Array("VP8X".utf8)
        bytes += [0x0A, 0x00, 0x00, 0x00]                     // chunk size 10
        bytes += [0x00, 0x00, 0x00, 0x00]                     // flags + reserved
        bytes += le24(width - 1)
        bytes += le24(height - 1)
        return Data(bytes)
    }

    // MARK: - Byte helpers

    private static func be32(_ value: Int) -> [UInt8] {
        let unsigned = UInt32(truncatingIfNeeded: value)
        return [
            UInt8((unsigned >> 24) & 0xFF), UInt8((unsigned >> 16) & 0xFF),
            UInt8((unsigned >> 8) & 0xFF), UInt8(unsigned & 0xFF),
        ]
    }

    private static func be16(_ value: Int) -> [UInt8] {
        let unsigned = UInt16(truncatingIfNeeded: value)
        return [UInt8((unsigned >> 8) & 0xFF), UInt8(unsigned & 0xFF)]
    }

    private static func le16(_ value: Int) -> [UInt8] {
        let unsigned = UInt16(truncatingIfNeeded: value)
        return [UInt8(unsigned & 0xFF), UInt8((unsigned >> 8) & 0xFF)]
    }

    private static func le24(_ value: Int) -> [UInt8] {
        let unsigned = UInt32(truncatingIfNeeded: value)
        return [
            UInt8(unsigned & 0xFF), UInt8((unsigned >> 8) & 0xFF), UInt8((unsigned >> 16) & 0xFF),
        ]
    }
}
