import Foundation
import SwiftUI
import Testing
import DesignSystem
@testable import OnboardingFeature

// MARK: - Source scans for type, copy and Release gating (CL-167, CL-168, Invariant 19)

private enum OnboardingSources {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let repoRoot = packageRoot.deletingLastPathComponent().deletingLastPathComponent()
    static let sources = packageRoot.appendingPathComponent("Sources/OnboardingFeature")

    /// Every Swift source of the package, by file name. Never empty in a real checkout.
    static func all() throws -> [String: String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        var files: [String: String] = [:]
        for name in names {
            files[name] = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
        }
        return files
    }

    static func repoFile(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }
}

/// The lines of `source` that sit inside an `#if DEBUG` branch (never its
/// `#else`), by index. Nested conditions are tracked; any enclosing DEBUG
/// branch counts.
private func debugGatedLines(_ source: String) -> Set<Int> {
    var stack: [Bool] = []   // per open #if: is this branch the DEBUG branch?
    var gated: Set<Int> = []
    for (index, raw) in source.components(separatedBy: "\n").enumerated() {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("#if ") {
            stack.append(line == "#if DEBUG")
        } else if line.hasPrefix("#elseif") || line == "#else" {
            if !stack.isEmpty { stack[stack.count - 1] = false }
        } else if line == "#endif" {
            _ = stack.popLast()
        } else if stack.contains(true) {
            gated.insert(index)
        }
    }
    return gated
}

@Suite("Onboarding copy, type and Release guards")
struct OnboardingCopyGuardTests {

    // MARK: R (CL-167)

    @Test("onboarding sources use Dynamic Type tokens")
    func onboardingSourcesUseDynamicTypeTokens() throws {
        let files = try OnboardingSources.all()
        #expect(files.count >= 15, "scanned only \(files.count) files")
        let pattern = #"\.font\(\.system\(|Font\.system\("#
        let fixed = files.flatMap { name, text in
            text.components(separatedBy: "\n").enumerated().compactMap { index, line in
                line.range(of: pattern, options: .regularExpression) == nil ? nil : "\(name):\(index + 1)"
            }
        }
        #expect(fixed.isEmpty, "fixed system font sizes: \(fixed)")

        // The goal numeral and its "min" label: both DesignSystem Dynamic Type
        // tokens, the numeral's ranked above the label's.
        let goal = try #require(files["DailyGoalStepView.swift"])
        let tile = try #require(goal.range(of: "Text(\"\\(minutes)\")")).upperBound
        let numeralFont = goal[tile...].prefix(80)
        #expect(numeralFont.contains(".font(.cf(.display))"), "the goal numeral is not on .cf(.display)")
        let label = try #require(goal.range(of: "Text(\"min\")")).upperBound
        #expect(goal[label...].prefix(60).contains(".font(.cfSubheadline)"), "the min label is not on .cfSubheadline")
        // `.cf(.display)` resolves `.largeTitle`; `.cfSubheadline` is `Font.subheadline.weight(.medium)`.
        #expect(CFTextStyle.display.textStyle == .largeTitle, "the numeral token is .largeTitle")

        // By construction: Apple's published point sizes for the two text
        // styles, xSmall through AX5 (HIG, Typography: Dynamic Type sizes).
        // `.largeTitle` is larger at every size, so the numeral never drops
        // below its label up to AX5.
        let largeTitle = [31, 32, 33, 34, 36, 38, 40, 44, 48, 52, 56, 60]
        let subheadline = [12, 13, 14, 15, 17, 19, 21, 25, 30, 36, 42, 49]
        #expect(largeTitle.count == DynamicTypeSize.allCases.count && subheadline.count == largeTitle.count)
        #expect(zip(largeTitle, subheadline).allSatisfy { $0 > $1 })
    }

    // MARK: S (CL-168)

    /// The fifteen WP-ONB-03 strings OD-25 approved as written.
    private static let approvedKeys = [
        "Learn more from every book", "Remember what you read", "Watch it add up",
        "Non-fiction, rewritten into chapters you can actually finish — at the depth you choose.",
        "Every chapter ends in a quiz, and what you get wrong comes back for review.",
        "Chapter by chapter, minute by minute. Your progress is yours and it stays with you.",
        "Keep your streak", "Want a daily nudge at the time you just picked?", "Yes, Remind Me",
        "Your topics are set", "Saved to your account, ready when you open the library.", "Topics",
        "None picked — the library opens on everything.", "Start Reading",
        "Start Reading — finish setup and open the library",
    ]

    /// The five comments that state a limitation and stay as they are.
    private static let truthClaimKeys = [
        "Yes, remind me — iOS will ask for permission next",
        "Daily reminder saved. It starts once you allow notifications.",
        "No daily reminder. You can turn one on in Settings.",
        "iOS will ask you to allow notifications next.",
        "This becomes your daily reminder setting.",
    ]

    @Test("first-run copy carries no owner-tunable marker")
    func firstRunCopyCarriesNoOwnerTunableMarker() throws {
        let comments = try OnboardingSources.repoFile("scripts/l10n-comments.json")
        let catalog = try OnboardingSources.repoFile("ChapterFlow/Localizable.xcstrings")
        let files = try OnboardingSources.all()
        #expect(!files.isEmpty && comments.count > 1_000 && catalog.count > 10_000, "scanned an empty input")
        for (name, text) in [("l10n-comments.json", comments), ("Localizable.xcstrings", catalog)] + files.map({ ($0, $1) }) {
            #expect(!text.contains("[owner-tunable]"), "\(name) still carries an [owner-tunable] marker")
        }

        let parsed = try JSONSerialization.jsonObject(with: Data(comments.utf8)) as? [String: Any]
        let entries = try #require(parsed)
        func comment(_ key: String) -> String? {
            if let text = entries[key] as? String { return text }
            return (entries[key] as? [String: String])?["ChapterFlow"]
        }
        for key in Self.approvedKeys {
            let text = comment(key)
            #expect(text?.contains("approved as written under OD-25") == true, "\(key): \(text ?? "no comment")")
        }
        // The five truth-claim comments are still there, and only they say so.
        for key in Self.truthClaimKeys {
            #expect(comment(key)?.contains("NOT owner-tunable") == true, "\(key) lost its comment")
        }
        #expect(comments.components(separatedBy: "NOT owner-tunable").count - 1 == Self.truthClaimKeys.count)
        // The approved wording is still the wording the screens use.
        let screens = files.values.joined()
        for key in Self.approvedKeys where key != "Start Reading" {
            #expect(screens.contains("\"\(key)\""), "\(key) is no longer the copy on screen")
        }
    }

    /// `SessionNotifications` schedules the daily reminder on the device, so no
    /// first-run screen may say that reminders are not being sent.
    @Test("first run says when the daily reminder starts, not that it is missing")
    func firstRunSaysWhenTheReminderStarts() throws {
        let screens = try OnboardingSources.all().values.joined()
        let catalog = try OnboardingSources.repoFile("ChapterFlow/Localizable.xcstrings")
        for key in [
            "Daily reminder saved. It starts once you allow notifications.",
            "Your daily reminder starts once you allow notifications.",
        ] {
            #expect(screens.contains("\"\(key)\""), "\(key) is not on screen")
            #expect(catalog.contains("\"\(key)\" : {"), "\(key) is not in the String Catalog")
        }
        #expect(!screens.contains("sending yet"))
        #expect(!catalog.contains("sending yet"))
    }

    // MARK: T (Invariant 19)

    @Test("onboarding test doubles and preview containers are declared only inside #if DEBUG")
    func doublesAndPreviewContainersAreDebugOnly() throws {
        let files = try OnboardingSources.all()
        let declaration = #"^\s*(public\s+|private\s+|fileprivate\s+|internal\s+)?(final\s+)?(actor|class|struct|enum)\s+(\w*(Mock|Fake|Spy|Stub|Preview)\w*)"#
        var declared: [String] = []
        var previews = 0
        var ungated: [String] = []
        for (name, text) in files {
            let gated = debugGatedLines(text)
            let lines = text.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                if let match = line.range(of: declaration, options: .regularExpression) {
                    let typeName = String(line[match]).split(separator: " ").last.map(String.init) ?? line
                    declared.append(typeName)
                    if !gated.contains(index) { ungated.append("\(name):\(index + 1) \(typeName)") }
                }
                if line.hasPrefix("#Preview") {
                    // A preview that builds the flow over the mock is a use of a double.
                    let body = lines[index..<min(index + 4, lines.count)].joined()
                    guard body.contains("OnboardingFlowPreviewContainer") || body.contains("MockOnboardingRepository")
                        || body.contains("TermsAgreementPreview") else { continue }
                    previews += 1
                    if !gated.contains(index) { ungated.append("\(name):\(index + 1) #Preview") }
                }
            }
        }
        // Refuse a vacuous scan: the named doubles must have been found.
        #expect(declared.contains("MockOnboardingRepository"), "the scan did not find MockOnboardingRepository: \(declared)")
        #expect(declared.contains("OnboardingFlowPreviewContainer"), "the scan did not find the preview container: \(declared)")
        #expect(previews >= 19, "found only \(previews) previews over the doubles")
        #expect(ungated.isEmpty, "declared or used outside #if DEBUG: \(ungated)")
    }
}
