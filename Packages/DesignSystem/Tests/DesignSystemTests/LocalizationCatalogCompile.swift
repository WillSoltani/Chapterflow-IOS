import Foundation

/// Runs the *real* catalog compile step behind ``LocalizationCatalogGuardTests``.
///
/// Everything else in this suite reads the committed `.xcstrings` JSON. That is
/// not enough to know a catalog works: at the revision before `R8`, all five
/// catalogs were valid JSON, carried 1,241 keys between them, were listed in
/// the right build phases — and compiled to **zero output files at exit status
/// 0**. Nothing in the repository noticed, because a `LocalizedStringKey` falls
/// back to its own key and English looked perfect.
///
/// So this drives `xcrun xcstringstool compile`, the same tool Xcode's build
/// runs, and then loads the result through `Bundle` — the same lookup
/// `LocalizedStringKey` performs at runtime.
enum LocalizationCatalogCompile {

    /// Wall-clock ceiling for one compile. Measured at ~0.2 s per catalog on
    /// the CI host; 60 s is a bound, not a budget. It exists so a wedged
    /// toolchain FAILS this lane instead of hanging the CI shard.
    static let deadline: TimeInterval = 60

    enum Failure: Error, CustomStringConvertible {
        case toolchainMissing(String)
        case timedOut(String, TimeInterval)
        case toolFailed(String, Int32, String)

        var description: String {
            switch self {
            case .toolchainMissing(let path):
                return "\(path) is not executable — xcstringstool needs the Xcode toolchain"
            case .timedOut(let catalog, let seconds):
                return "xcstringstool compile \(catalog) exceeded \(Int(seconds))s and was terminated"
            case .toolFailed(let catalog, let status, let output):
                return "xcstringstool compile \(catalog) exited \(status): \(output)"
            }
        }
    }

    /// Compiles `catalog` into a fresh directory and returns that directory.
    ///
    /// The directory doubles as a loadable bundle: `xcstringstool` writes
    /// `<language>.lproj/<catalog name>.strings` inside it, which is exactly the
    /// layout `Bundle` expects.
    static func compile(catalog: URL, into directory: URL) throws -> URL {
        let tool = "/usr/bin/xcrun"
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            throw Failure.toolchainMissing(tool)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = ["xcstringstool", "compile", "-o", directory.path, catalog.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()

        // Poll rather than `waitUntilExit()`: an unbounded wait is how a lane
        // stops being a gate. If the tool were to produce more output than the
        // pipe buffer holds it would block here too — and then hit the same
        // deadline and fail, which is the required behaviour either way.
        let limit = Date().addingTimeInterval(deadline)
        while process.isRunning && Date() < limit { usleep(20_000) }
        if process.isRunning {
            process.terminate()
            throw Failure.timedOut(catalog.lastPathComponent, deadline)
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(bytes: data, encoding: .utf8) ?? "<\(data.count) bytes of non-UTF-8 output>"
        guard process.terminationStatus == 0 else {
            throw Failure.toolFailed(catalog.lastPathComponent, process.terminationStatus, output)
        }
        return directory
    }

    /// Every file the compile produced, relative to `directory`.
    static func products(in directory: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: directory.path) else { return [] }
        var files: [String] = []
        for case let relative as String in walker {
            var isDirectory: ObjCBool = false
            let path = directory.appendingPathComponent(relative).path
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                files.append(relative)
            }
        }
        return files.sorted()
    }

    /// A scratch directory that removes itself, so the lane leaves nothing on
    /// the host whether it passes or fails.
    static func withScratchDirectory<T>(_ body: (URL) throws -> T) rethrows -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("l10n-compile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory)
    }

    /// A one-key catalog written to disk — the control that proves the rule
    /// this lane enforces is the rule that governs emission.
    static func controlCatalog(state: String, at url: URL) throws {
        let json = """
        {
          "sourceLanguage" : "en",
          "strings" : {
            "Control key" : {
              "localizations" : {
                "en" : {
                  "stringUnit" : {
                    "state" : "\(state)",
                    "value" : "Control key"
                  }
                }
              }
            }
          },
          "version" : "1.0"
        }
        """
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try json.write(to: url, atomically: true, encoding: .utf8)
    }
}
