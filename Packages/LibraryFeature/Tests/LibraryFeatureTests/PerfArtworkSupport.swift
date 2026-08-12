import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import LibraryFeature

// MARK: - Artwork fixtures shared by the performance budget suites
//
// Extracted from `PerfBudgetTests.swift` so the scroll-cost budgets and the
// memory-release budgets can use the same loader, the same stub transport and
// the same cover payloads without either file exceeding the 600-line budget.
//
// The stub transport is keyed BY URL. Suites in this package can run in
// parallel with one another, and a single global payload plus a single global
// request counter would let one suite's requests be counted against another's
// budget — a perf gate that fails or passes for a reason outside the test it
// names is not evidence.

let perfArtworkURL = "https://covers.example.test/perf/cover.jpg"
let perfMemoryArtworkURL = "https://covers.example.test/perf/memory-cover.jpg"
let perfBackgroundArtworkURL = "https://covers.example.test/perf/background-cover.jpg"

func makePerfLoader() -> BookArtworkLoader {
    let cache = URLCache(memoryCapacity: BookArtworkLoader.memoryCapacity, diskCapacity: 0)
    let configuration = BookArtworkLoader.makeConfiguration(
        cache: cache,
        protocolClasses: [PerfArtworkURLProtocol.self]
    )
    return BookArtworkLoader(configuration: configuration)
}

func perfURL(_ rawValue: String) -> BookArtworkURL {
    guard let url = BookArtworkURL(rawValue) else {
        preconditionFailure("perf fixture URL must be a valid artwork URL")
    }
    return url
}

func perfSolidImage(width: Int, height: Int) -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    guard let image = context?.makeImage() else {
        preconditionFailure("perf fixture image could not be created")
    }
    return image
}

/// Records the moment a decoded image's pixel buffer is actually freed.
///
/// A byte counter falling to zero proves the cache stopped *counting* an image.
/// It looks exactly the same whether the memory was released or is still
/// resident behind another reference — and "still resident" is the whole
/// failure this package is guarding against. This flag is flipped by the pixel
/// buffer's own deallocation, so it can tell the two apart.
final class PerfPixelReleaseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    var isReleased: Bool { lock.withLock { released } }

    func markReleased() { lock.withLock { released = true } }
}

/// A `CGImage` backed by a real pixel buffer that reports its own release.
///
/// The image owns a `CGDataProvider` over freshly allocated memory; when the
/// last reference to the image goes, Core Graphics releases the provider, the
/// provider's release callback frees the buffer and flips `flag`. If anything
/// anywhere still holds the image, the flag stays false — which is exactly the
/// assertion an image cache's release path needs.
func perfTrackedImage(width: Int, height: Int, flag: PerfPixelReleaseFlag) -> CGImage {
    let bytesPerRow = width * 4
    let byteCount = bytesPerRow * height
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 8)
    buffer.initializeMemory(as: UInt8.self, repeating: 0xFF, count: byteCount)

    // Retained here, balanced by `takeRetainedValue()` in the release callback,
    // which runs exactly once when the provider dies.
    let info = Unmanaged.passRetained(flag).toOpaque()
    guard let provider = CGDataProvider(
        dataInfo: info,
        data: buffer,
        size: byteCount,
        releaseData: { info, data, _ in
            if let info {
                Unmanaged<PerfPixelReleaseFlag>.fromOpaque(info).takeRetainedValue().markReleased()
            }
            UnsafeMutableRawPointer(mutating: data).deallocate()
        }
    ) else {
        preconditionFailure("perf tracked image provider could not be created")
    }

    guard let image = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    ) else {
        preconditionFailure("perf tracked image could not be created")
    }
    return image
}

func perfDownsample(_ data: Data, to pixelSize: CGSize) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(
        data as CFData,
        [kCGImageSourceShouldCache: false] as CFDictionary
    ) else { return nil }
    let maximumPixelDimension = max(1, Int(ceil(max(pixelSize.width, pixelSize.height))))
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
        kCGImageSourceShouldCacheImmediately: true
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

/// A book-cover-shaped JPEG: smooth gradients with typographic banding, so it
/// compresses to the few hundred kilobytes a real cover occupies while still
/// costing a real decode at full size. Pure noise would compress to megabytes
/// and overstate both the payload and the work.
func makeCoverJPEG(width: Int, height: Int) -> Data {
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
    for y in 0..<height {
        let bandRow = (y / max(1, height / 24)) % 2
        for x in 0..<width {
            let index = y * bytesPerRow + x * 4
            let horizontal = UInt8(x * 200 / max(1, width))
            let vertical = UInt8(y * 160 / max(1, height))
            let band: UInt8 = bandRow == 0 ? 30 : 0
            pixels[index] = horizontal &+ band
            pixels[index + 1] = vertical &+ band
            pixels[index + 2] = 200 &- vertical
            pixels[index + 3] = 255
        }
    }
    let context = pixels.withUnsafeMutableBytes { buffer -> CGContext? in
        CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
    }
    guard let image = context?.makeImage() else { return Data() }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil
    ) else { return Data() }
    CGImageDestinationAddImage(
        destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
    )
    CGImageDestinationFinalize(destination)
    return data as Data
}

final class PerfArtworkURLProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private var payloads: [String: Data] = [:]
    private var counts: [String: Int] = [:]

    func requestCount(for rawURL: String) -> Int {
        lock.withLock { counts[rawURL] ?? 0 }
    }

    func reset(data: Data, for rawURL: String) {
        lock.withLock {
            payloads[rawURL] = data
            counts[rawURL] = 0
        }
    }

    func take(_ rawURL: String) -> Data? {
        lock.withLock {
            guard let payload = payloads[rawURL] else { return nil }
            counts[rawURL, default: 0] += 1
            return payload
        }
    }
}

final class PerfArtworkURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = PerfArtworkURLProtocolState()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let data = Self.state.take(url.absoluteString),
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "image/jpeg"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
