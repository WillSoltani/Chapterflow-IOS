import Foundation

/// Why the extension refused to attach media.
///
/// Every case is a *deliberate* refusal that degrades to the plain notification.
/// None of them may cause the notification to be dropped, and none of them may
/// produce content that claims an image the user cannot see.
///
/// The raw values are stable, non-identifying diagnostic strings: they name the
/// rule that fired, never the URL, host, payload, or account.
///
/// It is also an `Error`, so a `RichMediaByteSource` can refuse **by name**
/// rather than throwing something anonymous the loader could only report as
/// `.transportFailure` — that is how an off-allow-list redirect reaches the
/// caller as `.redirectNotAllowed`.
public enum RichMediaRefusal: String, Error, Sendable, Equatable, CaseIterable {
    /// The media URL was not `https://`.
    case insecureScheme
    /// The media URL embedded a user/password — a credential the extension has
    /// no business forwarding.
    case embeddedCredentials
    /// The media host is not a ChapterFlow-controlled host.
    case hostNotAllowed
    /// The media URL specified a non-default port.
    case nonDefaultPort
    /// The response redirected to a URL the host allow-list refuses. The hop was
    /// cut before a task existed for that host, so no socket was ever opened to
    /// it — the allow-list binds every hop, not just the payload's URL.
    case redirectNotAllowed
    /// The response status was not 2xx.
    case httpStatusNotOK
    /// The response declared a `Content-Length` above `maxByteCount`; refused
    /// before a single body byte was read.
    case declaredSizeOverBudget
    /// The streamed body exceeded `maxByteCount` (no or dishonest
    /// `Content-Length`); the stream was abandoned at the limit.
    case bodySizeOverBudget
    /// The response MIME type is not an accepted image type.
    case unsupportedMediaType
    /// The bytes received are not the image type the response declared.
    case declaredTypeMismatch
    /// The image's own header describes a decode larger than
    /// `maxDecodedByteCount`.
    case decodedSizeOverBudget
    /// The response body was empty.
    case emptyBody
    /// The wall-clock deadline elapsed before the body finished.
    case deadlineExceeded
    /// The work was cancelled (service-extension time expiry, or teardown).
    case cancelled
    /// The transport failed (offline, DNS, TLS, reset, timeout).
    case transportFailure
    /// The media was fetched and measured, but the local temporary file or the
    /// system attachment could not be created.
    case localWriteFailed
}

/// Media the extension actually received and measured, ready to be written to a
/// temporary file and wrapped in a `UNNotificationAttachment`.
///
/// `uniformTypeIdentifier` and `suggestedFilename` are derived from the image's
/// **own header bytes**, not from the URL's path extension — the app never
/// declares a media type it has not measured.
public struct RichMediaAsset: Sendable, Equatable {
    public let data: Data
    public let format: RichMediaImageFormat
    public let pixelWidth: Int
    public let pixelHeight: Int

    public var uniformTypeIdentifier: String { format.uniformTypeIdentifier }
    public var suggestedFilename: String { "cf-notification-image.\(format.fileExtension)" }

    public init(data: Data, format: RichMediaImageFormat, pixelWidth: Int, pixelHeight: Int) {
        self.data = data
        self.format = format
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// The result of a bounded media fetch: either measured media, or a named
/// refusal that degrades to the plain notification.
public enum RichMediaOutcome: Sendable, Equatable {
    case fetched(RichMediaAsset)
    case refused(RichMediaRefusal)

    /// The refusal reason, or `nil` when media was fetched.
    public var refusal: RichMediaRefusal? {
        if case .refused(let reason) = self { return reason }
        return nil
    }

    /// The fetched asset, or `nil` when the fetch was refused.
    public var asset: RichMediaAsset? {
        if case .fetched(let asset) = self { return asset }
        return nil
    }
}
