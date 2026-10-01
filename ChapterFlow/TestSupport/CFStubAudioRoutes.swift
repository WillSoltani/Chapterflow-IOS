#if DEBUG
import Foundation

// swiftlint:disable line_length
/// The hermetic narration overlay for XCUITests (W1-AUDIO-DOWNLOADS, CL-021).
///
/// Enabled only by `CF_STUB_AUDIO=1` in the launch environment. With the
/// variable unset it answers `nil` for EVERY path, so no other journey's server
/// changes. ``CFStubURLProtocol`` asks it before ``CFStubRoutes``: the table's
/// longest-prefix match would otherwise answer `…/chapters/1/audio` with the
/// chapter body served for `/book/books/b-atomic-habits/chapters/1`.
///
/// It serves two things:
///  • `GET …/chapters/{n}/audio?mode=plan` — the DEPLOYED body shape: the raw
///    plan (`audio/route.ts:549`, `JSON.stringify(result.plan)`) with segment
///    `type` (`audio-narration-core.ts:537-561`). Its segment URLs are `file://`
///    URLs to a WAV file of silence written on the device at first use, because
///    AVFoundation loads media outside `URLProtocol` and a remote URL would reach
///    the network. The route is billable in production; this never calls it.
///  • `GET /book/me/entitlements` — a Pro account, because the plan route and
///    the app's Listen control are both Pro-gated.
nonisolated enum CFStubAudioRoutes {

    static let environmentKey = "CF_STUB_AUDIO"

    static func response(for path: String, method: String, query: String?) -> CFStubRoutes.Response? {
        guard ProcessInfo.processInfo.environment[environmentKey] == "1", method == "GET" else { return nil }
        if path == "/book/me/entitlements" {
            return json(entitlementPro)
        }
        if let (bookId, chapter) = audioPlanTarget(path: path),
           query?.split(separator: "&").contains("mode=plan") == true {
            guard let segment = silentSegment else {
                return CFStubRoutes.Response(
                    statusCode: 503,
                    body: Data(#"{"error":{"code":"tts_unavailable","message":"Stub: could not write the audio file"}}"#.utf8),
                    contentType: "application/json",
                    cachePolicy: .notAllowed
                )
            }
            return json(plan(bookId: bookId, chapter: chapter, segment: segment))
        }
        return nil
    }

    // MARK: - Routing

    /// `/book/books/{bookId}/chapters/{n}/audio` → (bookId, n).
    private static func audioPlanTarget(path: String) -> (String, Int)? {
        let parts = path.split(separator: "/")
        guard parts.count == 6, parts[0] == "book", parts[1] == "books", parts[3] == "chapters",
              parts[5] == "audio", let chapter = Int(parts[4]), chapter >= 1 else { return nil }
        return (String(parts[2]), chapter)
    }

    private static func json(_ body: String) -> CFStubRoutes.Response {
        CFStubRoutes.Response(
            statusCode: 200,
            body: Data(body.utf8),
            contentType: "application/json",
            cachePolicy: .notAllowed
        )
    }

    // MARK: - Bodies

    private static func plan(bookId: String, chapter: Int, segment: (url: URL, bytes: Int)) -> String {
        """
        {"version":1,"bookId":"\(bookId)","chapterNumber":\(chapter),"tone":"direct","variant":"medium","expiresAt":"2099-01-01T00:00:00.000Z","segments":[{"segmentId":"summary","type":"summary","url":"\(segment.url.absoluteString)","contentLength":\(segment.bytes),"durationSeconds":\(Int(silenceSeconds)),"rangeSupported":true}]}
        """
    }

    private static let entitlementPro = """
    {"entitlement":{"plan":"PRO","proStatus":"active","proSource":"apple","freeBookSlots":999,"unlockedBookIds":[],"unlockedBooksCount":0,"remainingFreeStarts":999,"currentPeriodEnd":"2027-01-01T00:00:00Z","cancelAtPeriodEnd":false,"licenseKey":null,"licenseExpiresAt":null},"paywall":null}
    """

    // MARK: - The audio file

    /// Long enough that a journey never sees the chapter end under it.
    private static let silenceSeconds = 180.0

    /// A mono 8 kHz 16-bit PCM WAV of silence in Caches, written once per process.
    /// `nil` when it cannot be written; the plan route then answers 503 so the
    /// journey fails visibly rather than playing nothing.
    private static let silentSegment: (url: URL, bytes: Int)? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let url = caches.appending(path: "CFStubAudio-silence.wav")
        let sampleRate = 8_000
        let dataBytes = Int(silenceSeconds) * sampleRate * 2
        var wav = Data()
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        func append(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + dataBytes))
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        wav.append(contentsOf: Array("data".utf8)); append(UInt32(dataBytes))
        wav.append(Data(count: dataBytes))
        do {
            try wav.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return (url, wav.count)
    }()
}
// swiftlint:enable line_length
#endif
