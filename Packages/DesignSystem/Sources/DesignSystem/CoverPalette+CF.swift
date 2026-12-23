import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One muted cover colour, designed for each scheme: the dark value is one step
/// lighter, so the cover holds its edge on a black page.
public struct CFCoverTint: Sendable, Hashable {
    public let name: String
    /// sRGB components in 0…1.
    let light: [Double]
    let dark: [Double]
    /// The scheme-adaptive colour.
    public let color: Color

    init(_ name: String, light: UInt32, dark: UInt32) {
        self.name = name
        self.light = Self.components(light)
        self.dark = Self.components(dark)
        color = Self.adaptive(light: self.light, dark: self.dark)
    }

    private static func adaptive(light: [Double], dark: [Double]) -> Color {
#if canImport(UIKit)
        return Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        })
#else
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        })
#endif
    }

    /// `#RRGGBB` of the light value, for the places that can only carry one
    /// fixed colour: the widget, the Live Activity, a Spotlight thumbnail.
    public var hex: String {
        "#" + light.map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
    }

    private static func components(_ rgb: UInt32) -> [Double] {
        [16, 8, 0].map { Double((rgb >> $0) & 0xFF) / 255 }
    }
}

/// The colours of generated book covers.
///
/// A book whose cover has no colour of its own gets one of these, chosen from
/// its identity. The choice is a fixed function (FNV-1a over the UTF-8 bytes),
/// not `Hasher`, which is seeded anew on every launch: a book keeps its colour
/// on every screen, launch and device.
public enum CFCoverPalette {

    /// The ten cover colours. The ORDER is part of the contract: moving, adding
    /// or removing an entry gives most books a new colour.
    public static let tints: [CFCoverTint] = [
        CFCoverTint("slate", light: 0x54708C, dark: 0x66829E),
        CFCoverTint("lagoon", light: 0x3F7C80, dark: 0x4F8E92),
        CFCoverTint("sage", light: 0x5C7D5E, dark: 0x6C8E6E),
        CFCoverTint("olive", light: 0x7A783D, dark: 0x8E8C50),
        CFCoverTint("ochre", light: 0x966E35, dark: 0xAA8248),
        CFCoverTint("clay", light: 0xA05E48, dark: 0xB2705A),
        CFCoverTint("rose", light: 0x9C5670, dark: 0xAE6882),
        CFCoverTint("plum", light: 0x7D5B94, dark: 0x906EA8),
        CFCoverTint("indigo", light: 0x5C62A6, dark: 0x7076B8),
        CFCoverTint("umber", light: 0x6E6259, dark: 0x82756B)
    ]

    /// How far the bottom of a palette cover fades towards the page.
    public static let gradientEndOpacity = 0.8

    /// The colour of the book `bookId` names.
    public static func tint(forBook bookId: String) -> CFCoverTint {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bookId.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return tints[Int(hash % UInt64(tints.count))]
    }

    /// The server's cover colour as `#RRGGBB`, or `nil` when it sent none or
    /// something that is not six hex digits.
    public static func usableServerHex(_ hex: String?) -> String? {
        guard var digits = hex?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if digits.hasPrefix("#") { digits.removeFirst() }
        guard digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return "#" + digits
    }

    /// The colour to draw: the server's when usable, else the book's own, else
    /// `nil` (nothing says which book this is).
    public static func color(serverHex: String?, bookId: String?) -> Color? {
        if let server = usableServerHex(serverHex) { return Color(hex: server) }
        return bookId.map { tint(forBook: $0).color }
    }

    /// ``color(serverHex:bookId:)`` as one fixed `#RRGGBB`.
    public static func hex(serverHex: String?, bookId: String?) -> String? {
        usableServerHex(serverHex) ?? bookId.map { tint(forBook: $0).hex }
    }
}
