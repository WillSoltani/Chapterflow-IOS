import Foundation

/// Image container formats the notification service extension will attach.
public enum RichMediaImageFormat: String, Sendable, Equatable, CaseIterable {
    case jpeg
    case png
    case gif
    case webp

    public var uniformTypeIdentifier: String {
        switch self {
        case .jpeg: return "public.jpeg"
        case .png:  return "public.png"
        case .gif:  return "com.compuserve.gif"
        case .webp: return "org.webmproject.webp"
        }
    }

    public var fileExtension: String {
        switch self {
        case .jpeg: return "jpeg"
        case .png:  return "png"
        case .gif:  return "gif"
        case .webp: return "webp"
        }
    }

    public var mimeType: String {
        switch self {
        case .jpeg: return "image/jpeg"
        case .png:  return "image/png"
        case .gif:  return "image/gif"
        case .webp: return "image/webp"
        }
    }
}

/// What the image's own header bytes say the image is.
///
/// This is the *measured* description of the media — the app never states a
/// media type or a size it has not read out of the bytes it holds.
public struct RichMediaImageHeader: Sendable, Equatable {
    public let format: RichMediaImageFormat
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(format: RichMediaImageFormat, pixelWidth: Int, pixelHeight: Int) {
        self.format = format
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// Bytes the system would need to hold this image decoded, at 4 bytes per
    /// pixel (8-bit RGBA — the worst case for the formats accepted here).
    ///
    /// Returns `Int.max` on overflow so a hostile header can only ever *fail*
    /// the memory ceiling, never wrap around and pass it.
    public var estimatedDecodedByteCount: Int {
        let (pixels, pixelsOverflowed) = pixelWidth.multipliedReportingOverflow(by: pixelHeight)
        guard !pixelsOverflowed else { return Int.max }
        let (bytes, bytesOverflowed) = pixels.multipliedReportingOverflow(by: 4)
        return bytesOverflowed ? Int.max : bytes
    }
}

/// Reads image dimensions out of container headers using Foundation only, so the
/// **memory ceiling is checked before any decoder ever sees the bytes**.
///
/// Handing a 30 000 × 30 000 pixel PNG to the system inside a notification
/// service extension is exactly how the extension gets killed for exceeding its
/// memory limit — and a killed extension means the user gets a degraded
/// notification instead of the enrichment. Parsing the header first costs a few
/// dozen bytes and makes the ceiling enforceable.
public enum ImageHeaderInspector {

    /// Bytes inspected when locating a JPEG frame header. Bounded so a hostile
    /// file full of huge non-frame segments cannot make inspection expensive.
    static let scanLimit = 512 * 1024

    /// Returns the measured header, or `nil` when `data` is not one of the
    /// accepted formats or its header is truncated/malformed.
    public static func inspect(_ data: Data) -> RichMediaImageHeader? {
        let bytes = [UInt8](data.prefix(scanLimit))
        if let header = png(bytes) { return header }
        if let header = gif(bytes) { return header }
        if let header = webp(bytes) { return header }
        if let header = jpeg(bytes) { return header }
        return nil
    }

    // MARK: - PNG

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private static func png(_ bytes: [UInt8]) -> RichMediaImageHeader? {
        // 8-byte signature, 4-byte chunk length, "IHDR", width (BE32), height (BE32).
        guard bytes.count >= 24, Array(bytes[0..<8]) == pngSignature else { return nil }
        guard bytes[12] == 0x49, bytes[13] == 0x48, bytes[14] == 0x44, bytes[15] == 0x52 else { return nil }
        let width = be32(bytes, at: 16)
        let height = be32(bytes, at: 20)
        return makeHeader(.png, width, height)
    }

    // MARK: - GIF

    private static func gif(_ bytes: [UInt8]) -> RichMediaImageHeader? {
        // "GIF87a" / "GIF89a", then logical screen width/height as LE16.
        guard bytes.count >= 10 else { return nil }
        let signature = Array(bytes[0..<6])
        let gif87a: [UInt8] = [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]
        let gif89a: [UInt8] = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]
        guard signature == gif87a || signature == gif89a else { return nil }
        return makeHeader(.gif, Int(le16(bytes, at: 6)), Int(le16(bytes, at: 8)))
    }

    // MARK: - WebP

    private static func webp(_ bytes: [UInt8]) -> RichMediaImageHeader? {
        // "RIFF" <size BE-agnostic> "WEBP" <chunk fourcc> …
        guard bytes.count >= 30 else { return nil }
        guard Array(bytes[0..<4]) == Array("RIFF".utf8), Array(bytes[8..<12]) == Array("WEBP".utf8) else {
            return nil
        }
        let chunk = Array(bytes[12..<16])
        switch chunk {
        case Array("VP8X".utf8):
            // Canvas width-1 / height-1 as 24-bit little-endian at offset 24.
            let width = Int(le24(bytes, at: 24)) + 1
            let height = Int(le24(bytes, at: 27)) + 1
            return makeHeader(.webp, width, height)
        case Array("VP8 ".utf8):
            // Lossy: keyframe start code 0x9D 0x01 0x2A at offset 23, then 14-bit w/h.
            guard bytes.count >= 30, bytes[23] == 0x9D, bytes[24] == 0x01, bytes[25] == 0x2A else { return nil }
            let width = Int(le16(bytes, at: 26) & 0x3FFF)
            let height = Int(le16(bytes, at: 28) & 0x3FFF)
            return makeHeader(.webp, width, height)
        case Array("VP8L".utf8):
            // Lossless: 0x2F signature at offset 20, then 14-bit width-1 / height-1.
            guard bytes.count >= 25, bytes[20] == 0x2F else { return nil }
            let packed = UInt32(bytes[21]) | (UInt32(bytes[22]) << 8) | (UInt32(bytes[23]) << 16) | (UInt32(bytes[24]) << 24)
            let width = Int(packed & 0x3FFF) + 1
            let height = Int((packed >> 14) & 0x3FFF) + 1
            return makeHeader(.webp, width, height)
        default:
            return nil
        }
    }

    // MARK: - JPEG

    /// Start-of-frame markers that carry dimensions (baseline, progressive,
    /// lossless and arithmetic variants). `0xC4`, `0xC8` and `0xCC` are
    /// deliberately excluded — they are DHT/JPG/DAC, not frame headers.
    private static let jpegFrameMarkers: Set<UInt8> = [
        0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7,
        0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF,
    ]

    private static func jpeg(_ bytes: [UInt8]) -> RichMediaImageHeader? {
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var index = 2
        while index + 3 < bytes.count {
            guard bytes[index] == 0xFF else { index += 1; continue }
            let marker = bytes[index + 1]
            // Padding fill bytes and standalone markers carry no length field.
            if marker == 0xFF { index += 1; continue }
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { index += 2; continue }
            if marker == 0xD9 || marker == 0xDA { return nil }  // end of image / start of scan
            let segmentLength = Int(be16(bytes, at: index + 2))
            guard segmentLength >= 2 else { return nil }
            if jpegFrameMarkers.contains(marker) {
                // marker(2) length(2) precision(1) height(2) width(2)
                guard index + 9 < bytes.count else { return nil }
                let height = Int(be16(bytes, at: index + 5))
                let width = Int(be16(bytes, at: index + 7))
                return makeHeader(.jpeg, width, height)
            }
            index += 2 + segmentLength
        }
        return nil
    }

    // MARK: - Helpers

    private static func makeHeader(
        _ format: RichMediaImageFormat,
        _ width: Int,
        _ height: Int
    ) -> RichMediaImageHeader? {
        guard width > 0, height > 0 else { return nil }
        return RichMediaImageHeader(format: format, pixelWidth: width, pixelHeight: height)
    }

    private static func be32(_ bytes: [UInt8], at offset: Int) -> Int {
        Int(UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3]))
    }

    private static func be16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private static func le16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func le24(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
    }
}
