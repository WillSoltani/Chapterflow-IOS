import Foundation
import SwiftUI
import Testing
@testable import DesignSystem

/// The app's `AccentColor` asset is the brand accent, in both schemes (CL-128).
///
/// The build names `AccentColor` as the global accent
/// (`ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME`), so it is what
/// `Color.accentColor`, `.tint` and every system alert resolve to. An asset
/// with no colour components resolves to Apple's default blue, which is what
/// the sign-in screens showed. This test reads the asset and the DesignSystem
/// constants together, so the two cannot drift apart.
///
/// What this does NOT prove: that the compiled catalog is the one the app
/// loads. Package tests do not load the app's asset catalog; the build setting
/// and the app's own screens are what tie them together.
@Suite("AccentColor asset — the brand accent in light and dark")
struct AccentColorAssetTests {

    @Test("AccentColor.colorset is the universal brand accent with a dark-luminosity variant")
    func accentColorAssetMatchesTheBrandAccent() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../../ChapterFlow/Assets.xcassets/AccentColor.colorset/Contents.json")
            .standardizedFileURL
        let data = try Data(contentsOf: url)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any], "Contents.json is not an object")
        let entries = try #require(root["colors"] as? [[String: Any]], "Contents.json has no colors array")

        let universal = entries.filter { $0["appearances"] == nil }
        let dark = entries.filter { Self.isDarkLuminosity($0["appearances"]) }
        #expect(entries.count == 2, "expected exactly a universal colour and a dark variant, found \(entries.count) entries")
        #expect(universal.count == 1, "expected one universal (any-appearance) colour")
        #expect(dark.count == 1, "expected one luminosity:dark colour")

        let light = try #require(universal.first.flatMap(Self.rgb), "the universal entry has no sRGB colour components")
        let night = try #require(dark.first.flatMap(Self.rgb), "the dark entry has no sRGB colour components")

        Self.expect(light, equals: Color.cfAccentLightRGB, "light")
        Self.expect(night, equals: Color.cfAccentDarkRGB, "dark")
    }

    // MARK: - Helpers

    private struct Components {
        let red: Double
        let green: Double
        let blue: Double
        let alpha: Double
    }

    private static func isDarkLuminosity(_ value: Any?) -> Bool {
        guard let appearances = value as? [[String: Any]], appearances.count == 1 else { return false }
        return appearances[0]["appearance"] as? String == "luminosity"
            && appearances[0]["value"] as? String == "dark"
    }

    /// The entry's colour, only when it is idiom `universal`, colour space
    /// `srgb`, and every component is a 0...1 float.
    private static func rgb(_ entry: [String: Any]) -> Components? {
        guard entry["idiom"] as? String == "universal",
              let color = entry["color"] as? [String: Any],
              color["color-space"] as? String == "srgb",
              let components = color["components"] as? [String: Any],
              let red = unit(components["red"]),
              let green = unit(components["green"]),
              let blue = unit(components["blue"]),
              let alpha = unit(components["alpha"])
        else { return nil }
        return Components(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// A component written as a float in 0...1. Integer (0-255) and hex forms
    /// are refused rather than guessed at.
    private static func unit(_ value: Any?) -> Double? {
        let text: String
        if let string = value as? String {
            text = string
        } else if let number = value as? NSNumber {
            text = number.stringValue
        } else {
            return nil
        }
        guard text.contains("."), !text.lowercased().hasPrefix("0x"),
              let parsed = Double(text), (0...1).contains(parsed)
        else { return nil }
        return parsed
    }

    private static func expect(_ asset: Components, equals brand: Color.CFAccentRGB, _ scheme: String) {
        let tolerance = 0.0005
        #expect(abs(asset.red - brand.red) <= tolerance, "\(scheme) red \(asset.red) ≠ brand \(brand.red)")
        #expect(abs(asset.green - brand.green) <= tolerance, "\(scheme) green \(asset.green) ≠ brand \(brand.green)")
        #expect(abs(asset.blue - brand.blue) <= tolerance, "\(scheme) blue \(asset.blue) ≠ brand \(brand.blue)")
        #expect(asset.alpha == 1, "\(scheme) alpha \(asset.alpha) ≠ 1")
    }
}
