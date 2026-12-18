// CFSnapshotRaster — rasterisation and pixel comparison for ``CFSnapshotRunner``.
//
// Comparison is done on a canonical bitmap (8-bit RGBA, sRGB, premultiplied,
// tightly packed) that both sides are converted into before a single pixel is
// read. That is deliberate: comparing two `NSBitmapImageRep`s in whatever
// colour space they happened to arrive in makes the *gate* depend on the
// decoder, and the usual way that gets "fixed" is by raising the tolerance
// until the noise disappears — which also raises it past real regressions.
// Normalising the colour space is the opposite of weakening it.
//
// The PNG bytes that get written are produced by the same path the original
// helper used, so references recorded before this target existed remain valid.

import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// A canonical bitmap: 8 bits per channel, RGBA, sRGB, `width * 4` bytes per row.
public struct CFSnapshotRaster: Sendable {
    public let width: Int
    public let height: Int
    let pixels: [UInt8]
}

extension CFSnapshotRaster {

    /// The result of a render: PNG bytes to write, and the image to compare.
    /// Both are optional on platforms with no bitmap back end — the render
    /// itself still happened, which is the part that can crash.
    ///
    /// `raster` is computed on demand: canonicalising a multi-megapixel image
    /// is not free, and the byte-identical fast path never needs it.
    struct Rendered {
        let png: Data?
        let image: CGImage?

        var raster: CFSnapshotRaster? {
            image.flatMap(CFSnapshotRaster.canonicalRaster(from:))
        }
    }

    struct Comparison: Sendable {
        let changedPixels: Int
        let totalPixels: Int
        let ratio: Double
        let changedRegion: CGRect
    }

    /// A per-pixel channel-sum delta above this counts as changed. Matches the
    /// threshold the original DesignSystem helper used, so existing references
    /// keep their meaning.
    static let channelDeltaThreshold: Double = 0.05

    // MARK: - Render

    @MainActor
    static func render(_ view: some View, size: CGSize, scale: CGFloat) -> Rendered? {
        let renderer = ImageRenderer(
            content: view.frame(width: size.width, height: size.height)
        )
        renderer.scale = scale

#if canImport(AppKit)
        guard
            let nsImage = renderer.nsImage,
            let tiff = nsImage.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        else { return nil }
        return Rendered(png: png, image: rep.cgImage)
#elseif canImport(UIKit)
        guard let uiImage = renderer.uiImage, let png = uiImage.pngData() else { return nil }
        return Rendered(png: png, image: uiImage.cgImage)
#else
        // No bitmap back end. The render above is still the assertion that the
        // view lays out without trapping; nothing here claims more than that.
        _ = renderer
        return Rendered(png: nil, image: nil)
#endif
    }

    /// Lays the view out at a fixed width and reports the height it wants.
    /// Used to prove Dynamic Type is actually applied rather than assumed.
    @MainActor
    static func intrinsicHeight(_ view: some View, width: CGFloat) -> CGFloat {
        let renderer = ImageRenderer(
            content: view.frame(width: width).fixedSize(horizontal: false, vertical: true)
        )
        var measured = CGSize.zero
        renderer.render { size, _ in measured = size }
        return measured.height
    }

    // MARK: - Decode

    static func raster(fromPNG data: Data) -> CFSnapshotRaster? {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return canonicalRaster(from: image)
    }

    static func canonicalRaster(from image: CGImage) -> CFSnapshotRaster? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let success = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let base = buffer.baseAddress,
                let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard success else { return nil }
        return CFSnapshotRaster(width: width, height: height, pixels: pixels)
    }

    // MARK: - Compare

    static func compare(_ lhs: CFSnapshotRaster, _ rhs: CFSnapshotRaster) -> Comparison {
        let width = min(lhs.width, rhs.width)
        let height = min(lhs.height, rhs.height)
        guard width > 0, height > 0 else {
            return Comparison(
                changedPixels: 1,
                totalPixels: 1,
                ratio: 1,
                changedRegion: .zero
            )
        }

        // Differently-sized renders are already a regression; every pixel
        // outside the overlap counts as changed rather than being ignored.
        let widest = max(lhs.width, rhs.width)
        let tallest = max(lhs.height, rhs.height)
        let total = widest * tallest
        var changed = total - (width * height)

        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        let threshold = channelDeltaThreshold * 255

        lhs.pixels.withUnsafeBufferPointer { left in
            rhs.pixels.withUnsafeBufferPointer { right in
                for y in 0 ..< height {
                    let leftRow = y * lhs.width * 4
                    let rightRow = y * rhs.width * 4
                    for x in 0 ..< width {
                        let l = leftRow + x * 4
                        let r = rightRow + x * 4
                        let delta =
                            abs(Int(left[l]) - Int(right[r]))
                            + abs(Int(left[l + 1]) - Int(right[r + 1]))
                            + abs(Int(left[l + 2]) - Int(right[r + 2]))
                        if Double(delta) > threshold {
                            changed += 1
                            if x < minX { minX = x }
                            if x > maxX { maxX = x }
                            if y < minY { minY = y }
                            if y > maxY { maxY = y }
                        }
                    }
                }
            }
        }

        let region: CGRect = minX <= maxX && minY <= maxY
            ? CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            : .zero
        return Comparison(
            changedPixels: changed,
            totalPixels: total,
            ratio: Double(changed) / Double(total),
            changedRegion: region
        )
    }

    // MARK: - Diff mask

    /// A white image with every changed pixel painted red — the artifact a
    /// human opens instead of squinting at two near-identical screenshots.
    static func diffMaskPNG(_ lhs: CFSnapshotRaster, _ rhs: CFSnapshotRaster) -> Data? {
        let width = min(lhs.width, rhs.width)
        let height = min(lhs.height, rhs.height)
        guard width > 0, height > 0 else { return nil }

        var mask = [UInt8](repeating: 255, count: width * height * 4)
        let threshold = channelDeltaThreshold * 255
        for y in 0 ..< height {
            for x in 0 ..< width {
                let l = y * lhs.width * 4 + x * 4
                let r = y * rhs.width * 4 + x * 4
                let delta =
                    abs(Int(lhs.pixels[l]) - Int(rhs.pixels[r]))
                    + abs(Int(lhs.pixels[l + 1]) - Int(rhs.pixels[r + 1]))
                    + abs(Int(lhs.pixels[l + 2]) - Int(rhs.pixels[r + 2]))
                guard Double(delta) > threshold else { continue }
                let m = y * width * 4 + x * 4
                mask[m] = 220
                mask[m + 1] = 30
                mask[m + 2] = 60
            }
        }
        return encodePNG(pixels: mask, width: width, height: height)
    }

    static func encodePNG(pixels: [UInt8], width: Int, height: Int) -> Data? {
        var buffer = pixels
        let image: CGImage? = buffer.withUnsafeMutableBytes { bytes -> CGImage? in
            guard
                let base = bytes.baseAddress,
                let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return nil }
            return context.makeImage()
        }
        guard let image else { return nil }

        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output as CFMutableData,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
