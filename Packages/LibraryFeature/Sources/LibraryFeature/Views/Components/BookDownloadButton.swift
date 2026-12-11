import SwiftUI
import DesignSystem
import Persistence

/// A download state driven by the owning `BookDetailModel`.
///
/// Every case is a claim about bytes on this device: `downloaded` is only ever
/// shown for content the manager has verified is still there.
public enum DownloadButtonState: Sendable, Equatable {
    case notDownloaded
    /// Accepted, nothing transferring yet.
    case queued
    case inProgress(fraction: Double)
    /// Stopped with partial content kept — the next tap resumes from here.
    case paused(fraction: Double)
    case downloaded
    /// Downloaded, for the first `covered` of the book's `total` chapters: the
    /// ones the server had unlocked. A later run adds chapters as they unlock.
    case downloadedChapters(covered: Int, total: Int)
    /// Downloaded, text and quizzes complete, with some narration still to come:
    /// the server's daily cap or a chapter whose audio was not ready (V8-03).
    /// Not a failure — Update fetches only what is missing.
    case downloadedNarrationPending
    case failed(String)
    /// The verified state is being read. Nothing is offered until it answers.
    case checking
    /// The verified state could not be read (CL-089). Neither "download" nor
    /// "downloaded" is claimed.
    case unavailable
}

/// A button that shows the offline-availability status of a book and triggers
/// or cancels downloads.
///
/// - `notDownloaded`: shows an arrow-down icon.
/// - `inProgress`: shows a circular progress ring with the fraction completed.
/// - `downloaded`: shows a filled checkmark badge.
/// - `failed`: shows a warning icon.
struct BookDownloadButton: View {
    let state: DownloadButtonState
    var canStartDownload = true
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onDelete: () -> Void

    var body: some View {
        switch state {
        case .notDownloaded:
            Button(action: onDownload) {
                Label("Download for offline use", systemImage: "arrow.down.circle")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfAccent)
            }
            .buttonStyle(.plain)
            .disabled(!canStartDownload)
            .opacity(canStartDownload ? 1 : 0.55)
            .accessibilityLabel("Download book for offline reading")

        case .queued:
            HStack(spacing: .cfSpacing8) {
                DownloadProgressRing(fraction: 0)
                    .frame(width: 22, height: 22)
                Text("Waiting to download")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle")
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel download")
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Download queued")

        case .inProgress(let fraction):
            HStack(spacing: .cfSpacing8) {
                DownloadProgressRing(fraction: fraction)
                    .frame(width: 22, height: 22)
                Text("Downloading \(Int(fraction * 100))%")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle")
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel download")
            }

        case .paused(let fraction):
            // Partial content is still on the device, so the action is Resume,
            // not Download: the transfer continues from where it stopped.
            Button(action: onDownload) {
                HStack(spacing: .cfSpacing8) {
                    DownloadProgressRing(fraction: fraction)
                        .frame(width: 22, height: 22)
                    Text("Paused at \(Int(fraction * 100))% — tap to resume")
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfSecondaryLabel)
                    Spacer()
                }
            }
            .buttonStyle(.plain)
            .disabled(!canStartDownload)
            .opacity(canStartDownload ? 1 : 0.55)
            .accessibilityLabel("Download paused at \(Int(fraction * 100)) percent. Tap to resume.")

        case .downloaded:
            HStack(spacing: .cfSpacing8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.cfAccent)
                Text("Available offline")
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .font(.cfCaption)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove download")
            }

        case .downloadedChapters(let covered, let total):
            HStack(spacing: .cfSpacing8) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(Color.cfAccent)
                Text("First \(covered) of \(total) chapters available offline")
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
                Button("Update", action: onDownload)
                    .font(.cf(.subhead))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.cfAccent)
                    .disabled(!canStartDownload)
                    .accessibilityLabel("Download newly unlocked chapters")
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .font(.cf(.caption))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove download")
            }

        case .downloadedNarrationPending:
            HStack(spacing: .cfSpacing8) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(Color.cfAccent)
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text("Available offline")
                        .font(.cf(.subhead))
                        .foregroundStyle(Color.cfSecondaryLabel)
                    Text("Some narration isn't downloaded yet")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                Button("Update", action: onDownload)
                    .font(.cf(.subhead))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.cfAccent)
                    .disabled(!canStartDownload)
                    .accessibilityLabel("Download remaining narration")
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .font(.cf(.caption))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove download")
            }

        case .checking:
            HStack(spacing: .cfSpacing8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking offline copy…")
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
            }
            .accessibilityElement(children: .combine)

        case .unavailable:
            HStack(spacing: .cfSpacing8) {
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(Color.cfSecondaryLabel)
                Text("Couldn't check this book's offline copy")
                    .font(.cf(.subhead))
                    .foregroundStyle(Color.cfSecondaryLabel)
                Spacer()
            }
            .accessibilityElement(children: .combine)

        case .failed(let message):
            // The reason is the whole point of this state: "it failed" is not
            // actionable, while "connect to Wi-Fi or turn off the Wi-Fi-only
            // setting" is the one sentence that lets the user fix it.
            Button(action: onDownload) {
                HStack(alignment: .top, spacing: .cfSpacing8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(Color.orange)
                    VStack(alignment: .leading, spacing: .cfSpacing4) {
                        Text(message)
                            .font(.cfSubheadline)
                            .foregroundStyle(Color.cfLabel)
                            .multilineTextAlignment(.leading)
                        Text("Tap to retry")
                            .font(.cf(.caption))
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)
            .disabled(!canStartDownload)
            .opacity(canStartDownload ? 1 : 0.55)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Download failed. \(message) Tap to retry.")
        }
    }
}

/// A thin circular progress ring used while a download is in progress.
struct DownloadProgressRing: View {
    let fraction: Double
    var lineWidth: CGFloat = 2.5

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.cfSecondaryFill, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(fraction))
                .stroke(Color.cfAccent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.3), value: fraction)
        }
    }
}

// MARK: - Previews

#Preview("Download States") {
    VStack(spacing: .cfSpacing24) {
        BookDownloadButton(
            state: .notDownloaded,
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .queued,
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .inProgress(fraction: 0.45),
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .paused(fraction: 0.32),
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .downloaded,
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .downloadedChapters(covered: 3, total: 12),
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .downloadedNarrationPending,
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .checking,
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .unavailable,
            onDownload: {}, onCancel: {}, onDelete: {}
        )
        BookDownloadButton(
            state: .failed("Network error"),
            onDownload: {}, onCancel: {}, onDelete: {}
        )
    }
    .padding(.cfSpacing16)
}
