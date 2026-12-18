import SwiftUI
import DesignSystem
import CoreKit

// MARK: - Designed states for the notebook
//
// Every state the notebook can be in has a treatment here, built from
// DesignSystem primitives (G-3): loading, empty, no-results, error, offline, and
// the two write-truth surfaces — the stuck-writes banner and the failed-write
// notice. None of them communicates status with colour alone; each pairs a
// symbol with words, and each is reachable from `NotebookView`.

// MARK: - Loading

/// Skeleton rows shown while the first page is loading.
struct NotebookLoadingState: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(0..<6, id: \.self) { _ in
                    NotebookRowSkeleton()
                    Divider().padding(.leading, 56)
                }
            }
            .background(Color.cfBackground)
            .clipShape(RoundedRectangle(cornerRadius: .cfRadius12))
            .padding(.cfSpacing16)
        }
        .accessibilityLabel("Loading your notebook")
    }
}

struct NotebookRowSkeleton: View {
    var body: some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            RoundedRectangle(cornerRadius: .cfRadius4)
                .fill(Color.cfSecondaryBackground)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                RoundedRectangle(cornerRadius: .cfRadius4)
                    .fill(Color.cfSecondaryBackground)
                    .frame(height: 14)
                    .frame(maxWidth: 200)
                RoundedRectangle(cornerRadius: .cfRadius4)
                    .fill(Color.cfSecondaryBackground)
                    .frame(height: 12)
                    .frame(maxWidth: .infinity)
                RoundedRectangle(cornerRadius: .cfRadius4)
                    .fill(Color.cfSecondaryBackground)
                    .frame(height: 12)
                    .frame(maxWidth: 160)
            }
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.vertical, .cfSpacing12)
        .redacted(reason: .placeholder)
    }
}

// MARK: - Empty / no results

struct NotebookEmptyState: View {
    var body: some View {
        CFEmptyState(
            systemImage: "note.text",
            title: "No Notes Yet",
            description: "Highlights, notes, and bookmarks you make while reading will appear here."
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct NotebookNoResultsState: View {
    let onClearFilters: () -> Void

    var body: some View {
        CFEmptyState(
            systemImage: "magnifyingglass",
            title: "No Results",
            description: "No entry matches the current search and filters.",
            actionLabel: "Clear Filters",
            action: onClearFilters
        )
        .padding(.vertical, .cfSpacing32)
    }
}

// MARK: - Load failure

/// The notebook could not be loaded. Offline is its own treatment because
/// "unknown" is not "empty": an unreachable server is never drawn as no notes.
struct NotebookLoadFailureState: View {
    let error: AppError
    let onRetry: () -> Void

    var body: some View {
        Group {
            if case .offline = error {
                CFErrorState(
                    title: "You're Offline",
                    message: "ChapterFlow can't reach your notebook right now, so it isn't showing one. Reconnect to see your notes.",
                    systemImage: "wifi.slash",
                    retryLabel: "Try Again",
                    retry: onRetry
                )
            } else {
                CFErrorState(
                    title: "Couldn't Load Notebook",
                    message: userFacing.message,
                    retryLabel: "Try Again",
                    retry: onRetry
                )
            }
        }
        .padding(.cfSpacing24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Approved, privacy-safe copy. The raw error never reaches the screen.
    private var userFacing: UserFacingError {
        UserFacingError.mapping(error) ?? UserFacingError(category: .serviceUnavailable)
    }
}

/// A refresh that failed over a notebook that already has notes in it.
///
/// The notes stay on screen and this says, inline above them, that they may not
/// be current. The full-screen ``NotebookLoadFailureState`` is reserved for a
/// load with nothing behind it: a transient failure must not erase valid cached
/// content (AGENTS §15).
struct NotebookRefreshFailureBanner: View {
    let error: AppError
    let onRetry: () -> Void

    var body: some View {
        CFInlineStateView(
            state: CFInlineState(
                kind: isOffline ? .offline : .error,
                title: title,
                message: message
            ),
            retryAction: CFInlineRetryAction("Try Again", action: onRetry)
        )
        .padding(.horizontal, .cfSpacing16)
        .padding(.bottom, .cfSpacing8)
    }

    private var isOffline: Bool {
        if case .offline = error { return true }
        return false
    }

    private var title: String {
        isOffline ? "Showing Your Saved Notebook" : "Couldn't Refresh Your Notebook"
    }

    private var message: String {
        isOffline
            ? "You're offline. These are the notes already on this device, so they may be missing changes made elsewhere."
            : "\(userFacing.message) The notes below are the ones already on this device."
    }

    /// Approved, privacy-safe copy. The raw error never reaches the screen.
    private var userFacing: UserFacingError {
        UserFacingError.mapping(error) ?? UserFacingError(category: .serviceUnavailable)
    }
}

// MARK: - Write-truth banners

/// Shown while retained writes are no longer being retried. It says "stuck", not
/// "lost", because the text is still on the device, and it only offers a retry
/// when a retry could actually land.
struct NotebookBlockedWritesBanner: View {
    /// `nil`: the app could not read what it holds, so it says that instead of
    /// a number (unknown is not zero).
    let blockedCount: Int?
    let retryableCount: Int
    let onRetry: () -> Void

    var body: some View {
        CFInlineStateView(
            state: CFInlineState(
                kind: .error,
                title: title,
                message: message
            ),
            retryAction: retryableCount > 0 ? CFInlineRetryAction("Try Again", action: onRetry) : nil
        )
        .padding(.horizontal, .cfSpacing16)
        .padding(.bottom, .cfSpacing8)
    }

    private var title: String {
        guard let blockedCount else { return Self.unknownCopy.title }
        return blockedCount == 1 ? "1 Change Isn't Saved" : "\(blockedCount) Changes Aren't Saved"
    }

    private var message: String {
        if blockedCount == nil { return Self.unknownCopy.message }
        return retryableCount > 0
            ? "Your text is kept on this device. ChapterFlow stopped retrying — try again when you're ready."
            : "Your text is kept on this device. ChapterFlow can't save these to your account yet, so it won't pretend it has."
    }

    /// Said when the count is unknown. Localizable, and passed to the inline
    /// state as a value, like the counted copy above.
    private static let unknownCopy = (
        title: String(localized: "Can't Check Your Unsaved Changes"),
        message: String(localized: "ChapterFlow couldn't read the changes kept on this device, so it can't say whether they're saved. Nothing was deleted.")
    )
}

/// The treatment for the write that just failed.
struct NotebookMutationNoticeBanner: View {
    let notice: NotebookMutationNotice
    /// A failed or retry-ceilinged write exists that Try Again could land.
    var canRetry = true
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        CFInlineStateView(
            state: CFInlineState(kind: kind, title: title, message: message),
            retryAction: notice.isRetryable && canRetry ? CFInlineRetryAction("Try Again", action: onRetry) : nil
        )
        .padding(.horizontal, .cfSpacing16)
        .padding(.bottom, .cfSpacing8)
        .overlay(alignment: .topTrailing) {
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .padding(.cfSpacing12)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
    }

    private var kind: CFInlineState.Kind {
        notice == .queuedOffline ? .offline : .error
    }

    private var title: String {
        switch notice {
        case .writeNotSupported: return "Not Saved to Your Account"
        case .queuedOffline:     return "Saved on This Device"
        case .writeFailed:       return "Couldn't Save That Change"
        }
    }

    private var message: String {
        switch notice {
        case .writeNotSupported:
            return "ChapterFlow can't save this change to your account yet. Your text is kept here and nothing was lost."
        case .queuedOffline:
            return "You're offline. ChapterFlow will send this change when you're back on a connection."
        case .writeFailed:
            return "Your text is kept here. ChapterFlow will keep trying, or you can try again now."
        }
    }
}
