import Foundation
import Testing

@Suite("AppFeature test accounts are hermetic")
struct HermeticAccountsRootTests {
    @Test("every AppModel test call supplies an account loader and no call uses the bare production loader")
    func testSourcesUseExplicitAccountLoaders() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let files = try #require(FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ))
        var appModelCalls = 0
        let modelCall = #/\bAppModel(?:\.init)?\s*\(/#
        let loaderArgument = #/^accountPersistenceLoader\s*:\s*(?!nil\s*$)\S/#
        let defaultLoader = #/\bDefaultAccountPersistenceLoader(?:\.init)?\s*\(\s*\)/#
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = Self.sourceCode(try String(contentsOf: file, encoding: .utf8))
            for match in text.matches(of: modelCall) {
                appModelCalls += 1
                let line = text[..<match.range.lowerBound].filter { $0 == "\n" }.count + 1
                let arguments = Self.arguments(in: text[match.range.upperBound...])
                let explicitLoader = arguments.contains {
                    $0.firstMatch(of: loaderArgument) != nil
                }
                #expect(explicitLoader, "\(file.lastPathComponent):\(line) uses the production accounts root")
            }
            for match in text.matches(of: defaultLoader) {
                let line = text[..<match.range.lowerBound].filter { $0 == "\n" }.count + 1
                Issue.record("\(file.lastPathComponent):\(line) constructs the bare production account loader")
            }
        }
        #expect(appModelCalls > 0, "the guard must scan AppModel test call sites")
    }

    private static func sourceCode(_ source: String) -> String {
        // Mask comment and string tokens while retaining their newlines for diagnostics.
        let token = #/\/\/[^\n]*|\/\*[\s\S]*?\*\/|#*"""[\s\S]*?"""#*|#*"(?:\\.|[^"\\\n])*"#*/#
        var code = source
        for match in source.matches(of: token).reversed() {
            let blank = match.output.map { $0 == "\n" ? "\n" : " " }.joined()
            code.replaceSubrange(match.range, with: blank)
        }
        return code
    }

    private static func arguments(in source: Substring) -> [String] {
        var result: [String] = []
        var depth = 0
        var start = source.startIndex
        for index in source.indices {
            let character = source[index]
            if depth == 0 && (character == "," || character == ")") {
                result.append(source[start..<index].trimmingCharacters(in: .whitespacesAndNewlines))
                if character == ")" { return result }
                start = source.index(after: index)
            }
            if "([{".contains(character) { depth += 1 }
            if ")]}".contains(character) { depth -= 1 }
        }
        return []
    }
}
