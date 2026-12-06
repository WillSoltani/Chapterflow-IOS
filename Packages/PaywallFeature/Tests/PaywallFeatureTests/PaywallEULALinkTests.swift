import Foundation
import Testing
@testable import PaywallFeature

struct PaywallEULALinkTests {
    @Test
    func footerLinksTheAppleStandardEULA() throws {
        let footer = try footerSource()
        #expect(footer.contains(#"Link("Terms of Use (EULA)", destination: PaywallFooterLinks.appleStandardEULA)"#))
    }

    @Test
    func appleStandardEULAIsApplesURL() {
        #expect(PaywallFooterLinks.appleStandardEULA.absoluteString
            == "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")
    }

    @Test
    func footerLinksAreLabelledAndWrapAtAccessibilitySizes() throws {
        let footer = try footerSource()
        #expect(footer.contains("ViewThatFits(in: .horizontal)"))
        #expect(footer.contains("VStack(spacing: .cfSpacing8) { footerLinks }"))
        #expect(footer.contains(".fixedSize(horizontal: true, vertical: false)"))
        for label in ["Terms of Service", "Privacy Policy", "Terms of Use (EULA)"] {
            #expect(footer.contains(".accessibilityLabel(\"\(label)\")"))
        }
    }

    private func footerSource() throws -> String {
        let view = try source("PaywallView.swift")
        let start = try #require(view.range(of: "// MARK: - Footer"))
        let end = try #require(view.range(of: "// MARK: - Success overlay"))
        return String(view[start.upperBound..<end.lowerBound])
    }

    private func source(_ filename: String) throws -> String {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = package.appendingPathComponent("Sources/PaywallFeature/\(filename)")
        return try String(contentsOf: file, encoding: .utf8)
    }
}
