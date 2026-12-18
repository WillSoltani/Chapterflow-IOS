import Foundation
import Testing
import CoreKit
@testable import EngagementFeature

/// V2-16 (OD-35 under OD-19): iOS has no equip route and no consumer for the
/// themes and frames the shop sells, so the cosmetics shop is drawn only when
/// the served flags explicitly enable `shop`. With the default flags (no config
/// held, or a config that does not name the key) the Insight Points screen is
/// the balance and the ledger only; an explicit `false` still removes the whole
/// Insight Points route (`RemoteKillSwitches`, W4).
@Suite("Insight Points cosmetics shop switch")
struct FlowPointsShopSwitchTests {

    @Test("the shop is offered only when the served flags explicitly enable it")
    func offersTheShopOnlyOnAnExplicitServedTrue() {
        let key = FeatureFlags.Flag.shop.rawValue
        #expect(!FlowPointsView.offersCosmeticsShop(FeatureFlags()), "no config held")
        #expect(!FlowPointsView.offersCosmeticsShop(FeatureFlags(served: [:])), "key absent")
        #expect(!FlowPointsView.offersCosmeticsShop(FeatureFlags(served: ["ai_tutor": true])), "other keys only")
        #expect(!FlowPointsView.offersCosmeticsShop(FeatureFlags(served: [key: false])), "explicit false")
        #expect(FlowPointsView.offersCosmeticsShop(FeatureFlags(served: [key: true])), "explicit true")
    }

    /// The view draws the Shop segment and the shop section only inside the
    /// switch: every use of `tabPicker` and `shopSection` sits in a block opened
    /// by the `offersCosmeticsShop` gate, and the "Shop" segment label lives only
    /// in `tabPicker`.
    @Test("the Shop segment and section are drawn only behind the shop switch")
    func shopSegmentAndSectionAreGatedInTheView() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/EngagementFeature/FlowPoints/FlowPointsView.swift")
        let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")

        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
        /// The opening lines of every block enclosing line `index`, innermost first.
        func enclosing(_ index: Int) -> [String] {
            var level = indent(lines[index])
            var openers: [String] = []
            for candidate in lines[..<index].reversed() {
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, indent(candidate) < level else { continue }
                // An `} else {` arm stops the walk at its own indent, so the
                // `if` that opened the true arm never counts as its gate.
                openers.append(trimmed)
                level = indent(candidate)
                if level == 0 { break }
            }
            return openers
        }
        func isUse(_ line: String, of name: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed == name || trimmed.hasPrefix("\(name) ") || trimmed.hasPrefix("\(name).")
        }

        var uses = 0
        for (index, line) in lines.enumerated() where isUse(line, of: "tabPicker") || isUse(line, of: "shopSection") {
            uses += 1
            let gate = enclosing(index).first { $0.contains("offersCosmeticsShop(") }
            #expect(gate?.hasPrefix("if ") == true,
                    "FlowPointsView.swift:\(index + 1) draws `\(line.trimmingCharacters(in: .whitespaces))` outside the shop switch")
        }
        #expect(uses >= 2, "found \(uses) uses of tabPicker/shopSection: the scan is broken")

        let shopLabels = lines.indices.filter { lines[$0].contains("Text(\"Shop\")") }
        #expect(!shopLabels.isEmpty, "no Shop segment label found: the scan is broken")
        for index in shopLabels {
            #expect(enclosing(index).contains { $0.contains("var tabPicker") },
                    "FlowPointsView.swift:\(index + 1) draws the Shop label outside tabPicker")
        }
    }
}
