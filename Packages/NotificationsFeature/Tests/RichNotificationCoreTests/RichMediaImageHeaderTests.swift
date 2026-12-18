import Testing
import Foundation
@testable import RichNotificationCore

/// The memory ceiling depends on reading dimensions out of the container header
/// before any decoder runs, so the parsers are pinned per format and at their
/// failure edges.
@Suite("RichMedia — image header inspection")
struct RichMediaImageHeaderTests {

    // MARK: - Format detection and dimensions

    @Test("PNG dimensions are read from IHDR")
    func pngDimensions() throws {
        let header = try #require(ImageHeaderInspector.inspect(RichMediaFixtures.png(width: 640, height: 480)))
        #expect(header.format == .png)
        #expect(header.pixelWidth == 640)
        #expect(header.pixelHeight == 480)
    }

    @Test("GIF dimensions are read from the logical screen descriptor")
    func gifDimensions() throws {
        let header = try #require(ImageHeaderInspector.inspect(RichMediaFixtures.gif(width: 200, height: 100)))
        #expect(header.format == .gif)
        #expect(header.pixelWidth == 200)
        #expect(header.pixelHeight == 100)
    }

    @Test("JPEG dimensions are read from the SOF0 frame header, past APP0")
    func jpegDimensions() throws {
        let header = try #require(ImageHeaderInspector.inspect(RichMediaFixtures.jpeg(width: 1024, height: 768)))
        #expect(header.format == .jpeg)
        #expect(header.pixelWidth == 1024)
        #expect(header.pixelHeight == 768)
    }

    @Test("WebP VP8X canvas dimensions are read as width-1/height-1")
    func webpDimensions() throws {
        let header = try #require(ImageHeaderInspector.inspect(RichMediaFixtures.webpVP8X(width: 300, height: 250)))
        #expect(header.format == .webp)
        #expect(header.pixelWidth == 300)
        #expect(header.pixelHeight == 250)
    }

    // MARK: - Rejection

    @Test("non-image and malformed data yield no header", arguments: [
        Data(),
        Data("not an image at all".utf8),
        Data([0x89, 0x50, 0x4E, 0x47]),                        // truncated PNG signature
        Data([0xFF, 0xD8, 0xFF, 0xD9]),                        // JPEG with no frame header
        Data(Array("RIFF".utf8) + [UInt8](repeating: 0, count: 40)),  // RIFF that is not WEBP
    ])
    func rejectsNonImages(data: Data) {
        #expect(ImageHeaderInspector.inspect(data) == nil)
    }

    @Test("a zero dimension is rejected rather than reported as a 0-byte decode")
    func rejectsZeroDimensions() {
        #expect(ImageHeaderInspector.inspect(RichMediaFixtures.png(width: 0, height: 480)) == nil)
        #expect(ImageHeaderInspector.inspect(RichMediaFixtures.png(width: 640, height: 0)) == nil)
    }

    @Test("a PNG whose IHDR chunk type is wrong is rejected")
    func rejectsWrongChunkType() {
        var bytes = [UInt8](RichMediaFixtures.png(width: 10, height: 10))
        bytes[12] = 0x58  // "X" instead of "I"
        #expect(ImageHeaderInspector.inspect(Data(bytes)) == nil)
    }

    // MARK: - Decoded-size estimate

    @Test("decoded size is width × height × 4")
    func decodedSizeEstimate() {
        let header = RichMediaImageHeader(format: .png, pixelWidth: 100, pixelHeight: 50)
        #expect(header.estimatedDecodedByteCount == 100 * 50 * 4)
    }

    @Test("a hostile header that would overflow saturates to Int.max, never wraps")
    func decodedSizeSaturatesOnOverflow() {
        let header = RichMediaImageHeader(
            format: .png,
            pixelWidth: Int(UInt32.max),
            pixelHeight: Int(UInt32.max)
        )
        #expect(header.estimatedDecodedByteCount == Int.max,
                "an overflowing decode estimate must fail the ceiling, not wrap past it")
    }

    @Test("a maximal PNG header is measured as an enormous decode, not a small file")
    func maximalPNGHeaderIsMeasuredHonestly() throws {
        // 24 bytes on the wire; ~4 GB decoded. This is the payload shape that
        // gets a notification service extension killed.
        let data = RichMediaFixtures.png(width: 32_000, height: 32_000)
        let header = try #require(ImageHeaderInspector.inspect(data))
        #expect(data.count < 100)
        #expect(header.estimatedDecodedByteCount == 32_000 * 32_000 * 4)
        #expect(header.estimatedDecodedByteCount > RichMediaBudget.standard.maxDecodedByteCount)
    }

    // MARK: - Format metadata

    @Test("every format states a UTI, extension and MIME type")
    func formatMetadata() {
        for format in RichMediaImageFormat.allCases {
            #expect(format.uniformTypeIdentifier.isEmpty == false)
            #expect(format.fileExtension.isEmpty == false)
            #expect(RichMediaBudget.standard.allowsMIMEType(format.mimeType),
                    "\(format) must be an accepted media type")
        }
    }
}
