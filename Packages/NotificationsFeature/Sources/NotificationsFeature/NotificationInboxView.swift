import SwiftUI
import Models
import DesignSystem
import CoreKit

// MARK: - NotificationInboxView

/// The in-app notification inbox.
///
/// Lists past notifications with unread state, a page at a time (Load More
/// appears only while the server says more follow). Tapping a row routes the
/// user via the `onOpenURL` callback (deep-link). "Mark All Read" posts to the
/// server and marks the rows read once the server acknowledges it.
public struct NotificationInboxView: View {

    @State private var model: NotificationInboxModel
    private let onOpenURL: (URL) -> Void

    public init(model: NotificationInboxModel, onOpenURL: @escaping (URL) -> Void) {
        _model = State(initialValue: model)
        self.onOpenURL = onOpenURL
    }

    public var body: some View {
        NavigationStack {
            content
                .navigationTitle("Notifications")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
                #endif
                .toolbar {
                    if model.unreadCount > 0 {
                        #if os(iOS)
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Mark All Read") {
                                Task { await model.markAllRead() }
                            }
                            .font(.cfSubheadline)
                            .disabled(model.isMarkingAllRead)
                            .accessibilityLabel("Mark all notifications as read")
                        }
                        #else
                        ToolbarItem(placement: .automatic) {
                            Button("Mark All Read") {
                                Task { await model.markAllRead() }
                            }
                            .disabled(model.isMarkingAllRead)
                            .accessibilityLabel("Mark all notifications as read")
                        }
                        #endif
                    }
                }
        }
        .task { await model.fetch() }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 0) {
            markAllReadNotice
            stateContent
        }
    }

    @ViewBuilder
    private var stateContent: some View {
        if model.isLoading && model.notifications.isEmpty {
            loadingView
        } else if let error = model.error, model.notifications.isEmpty {
            errorView(error)
        } else if model.notifications.isEmpty {
            emptyView
        } else {
            listView
        }
    }

    // MARK: - List

    private var listView: some View {
        List {
            if model.rowsOrigin == .cached, let failure = model.refreshFailure {
                refreshFailedBanner(failure)
            }
            if model.paginationNotice == .restartedFromFirstPage {
                restartedNotice
            }
            ForEach(model.notifications) { notification in
                NotificationRowView(notification: notification) { url in
                    onOpenURL(url)
                }
                .listRowInsets(EdgeInsets(
                    top: .cfSpacing8,
                    leading: .cfSpacing16,
                    bottom: .cfSpacing8,
                    trailing: .cfSpacing16
                ))
            }
            if model.hasMore {
                loadMoreRow
            }
        }
        .listStyle(.plain)
        .refreshable { await model.fetch() }
    }

    // MARK: - Paging

    /// Shown only while the server says more rows follow (`hasMore`).
    @ViewBuilder
    private var loadMoreRow: some View {
        VStack(spacing: .cfSpacing8) {
            if model.isLoadingMore {
                ProgressView()
                    .accessibilityLabel("Loading more notifications")
            } else {
                if let failure = model.loadMoreFailure {
                    Group {
                        switch failure {
                        case .offline:
                            Text("Couldn't load more. You're offline.")
                        case .couldNotRefresh:
                            Text("Couldn't load more notifications.")
                        }
                    }
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
                }
                Button {
                    Task { await model.loadMore() }
                } label: {
                    if model.loadMoreFailure == nil {
                        Text("Load More").font(.cfSubheadline)
                    } else {
                        Text("Try Again").font(.cfSubheadline)
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("notifications.loadMore")
                .accessibilityLabel("Load more notifications")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, .cfSpacing8)
    }

    /// The server refused the saved place in the list (400 `invalid_cursor`).
    private var restartedNotice: some View {
        HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
            Image(systemName: "arrow.clockwise")
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            Text("The list changed, so it was reloaded from the newest notifications.")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Dismiss") { model.dismissPaginationNotice() }
                .font(.cfFootnote)
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss the reload notice")
        }
        .padding(.vertical, .cfSpacing4)
        .listRowBackground(Color.cfSecondaryBackground)
    }

    // MARK: - States

    private var loadingView: some View {
        VStack(spacing: .cfSpacing16) {
            ProgressView()
                .controlSize(.large)
            Text("Loading notifications…")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("Loading notifications")
    }

    private func errorView(_ error: AppError) -> some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 48))
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            Text("Couldn't load notifications")
                .font(.cfHeadline)
                .foregroundStyle(Color.cfLabel)
            Text(error.localizedDescription)
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
            Button("Try Again") {
                Task { await model.fetch() }
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Retry loading notifications")
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyView: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "bell.slash")
                .font(.system(size: 48))
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            Text("No notifications yet")
                .font(.cfHeadline)
                .foregroundStyle(Color.cfLabel)
            Text("Your reading achievements and reminders will appear here.")
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("No notifications yet")
    }

    // MARK: - Owed mark-all-read

    /// Says what the app owes for mark-all-read, because the repository retains
    /// the mutation and replays it. Without this the screen would report a plain
    /// failure while the app quietly went on to apply the change.
    @ViewBuilder
    private var markAllReadNotice: some View {
        switch model.markAllReadClaim {
        case .none:
            EmptyView()
        case .retained:
            noticeBanner(
                symbol: "clock.arrow.circlepath",
                title: "Mark all read is saved",
                message: "Nothing is marked read yet. We'll finish it the next time you're online.",
                primary: ("Try Again", { await model.retryMarkAllRead() }),
                secondary: ("Cancel", { await model.cancelMarkAllRead() })
            )
        case .supersededByNewerNotifications:
            noticeBanner(
                symbol: "bell.badge",
                title: "Mark all read didn't run",
                message: "New notifications arrived first, so we left everything unread rather than "
                    + "clearing something you haven't seen.",
                primary: ("Mark All Read", { await model.retryMarkAllRead() }),
                secondary: ("Dismiss", { await model.dismissMarkAllReadNotice() })
            )
        case .abandoned:
            noticeBanner(
                symbol: "exclamationmark.triangle",
                title: "Couldn't mark all read",
                message: "Nothing was changed. You can try again.",
                primary: ("Try Again", { await model.retryMarkAllRead() }),
                secondary: ("Dismiss", { await model.dismissMarkAllReadNotice() })
            )
        }
    }

    private func noticeBanner(
        symbol: String,
        title: String,
        message: String,
        primary: (title: String, action: @Sendable () async -> Void),
        secondary: (title: String, action: @Sendable () async -> Void)
    ) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
                Image(systemName: symbol)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(title)
                        .font(.cf(.subhead))
                        .foregroundStyle(Color.cfLabel)
                    Text(message)
                        .font(.cf(.footnote))
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(title). \(message)")

            HStack(spacing: .cfSpacing16) {
                Button(primary.title) { Task { await primary.action() } }
                    .buttonStyle(.bordered)
                Button(secondary.title) { Task { await secondary.action() } }
                    .buttonStyle(.borderless)
                Spacer(minLength: 0)
            }
            .font(.cf(.subhead))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing16)
        .background(Color.cfSecondaryBackground)
    }

    /// The rows on screen are not from this refresh; the banner names why
    /// (CL-165): "offline" only for `AppError.offline`.
    private func refreshFailedBanner(_ failure: NotificationInboxFailure) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: .cfSpacing8) {
            Image(systemName: failure == .offline ? "wifi.slash" : "exclamationmark.arrow.circlepath")
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            Group {
                switch failure {
                case .offline:
                    Text("You're offline. Showing notifications saved earlier.")
                case .couldNotRefresh:
                    Text("Couldn't refresh. Showing notifications saved earlier.")
                }
            }
            .font(.cfFootnote)
            .foregroundStyle(Color.cfSecondaryLabel)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Try Again") { Task { await model.fetch() } }
                .font(.cfFootnote)
                .buttonStyle(.borderless)
                .accessibilityLabel("Try refreshing notifications again")
        }
        .padding(.vertical, .cfSpacing4)
        .listRowBackground(Color.cfSecondaryBackground)
        .accessibilityIdentifier("notifications.refreshFailed")
    }
}

// MARK: - Previews

#if DEBUG
@MainActor
private func makeModel(
    notifications: [AppNotification] = sampleNotifications,
    unreadCount: Int = 2,
    shouldThrow: Bool = false,
    claimState: MarkAllReadClaimState = .none,
    origin: NotificationInboxOrigin = .server,
    nextCursor: String? = nil
) -> NotificationInboxModel {
    let repo = FakeNotificationInboxRepository(
        notifications: notifications,
        unreadCount: unreadCount
    )
    repo.shouldThrow = shouldThrow
    repo.stubbedClaimState = claimState
    repo.stubbedFirstPageOrigin = origin
    repo.stubbedNextCursor = nextCursor
    return NotificationInboxModel(repository: repo)
}

private let sampleNotifications: [AppNotification] = [
    AppNotification(
        notificationId: "n1",
        type: .badgeEarned,
        title: "Badge unlocked: Bookworm!",
        body: "You've completed your first book. Keep exploring more titles.",
        isRead: false,
        createdAt: "2024-01-16T10:00:00.000Z",
        deepLink: "chapterflow://profile"
    ),
    AppNotification(
        notificationId: "n2",
        type: .quizUnlocked,
        title: "New quiz available!",
        body: "Chapter 2 of Atomic Habits is ready to quiz. Test your knowledge now.",
        isRead: false,
        createdAt: "2024-01-16T09:00:00.000Z",
        deepLink: "chapterflow://library"
    ),
    AppNotification(
        notificationId: "n3",
        type: .streakReminder,
        title: "Don't break your streak!",
        body: "You're on a 5-day streak. Pass a chapter quiz today to keep it going.",
        isRead: true,
        createdAt: "2024-01-15T18:00:00.000Z",
        deepLink: "chapterflow://library"
    ),
    AppNotification(
        notificationId: "n4",
        type: .reviewDue,
        title: "4 cards due for review",
        body: "Your spaced repetition cards are ready.",
        isRead: true,
        createdAt: "2024-01-16T08:00:00.000Z",
        deepLink: "chapterflow://review"
    ),
    AppNotification(
        notificationId: "n5",
        type: .unknown("future_type"),
        title: "Something new happened",
        body: "A future server event — rendered generically so it never crashes.",
        isRead: false,
        createdAt: "2024-01-16T11:00:00.000Z",
        deepLink: nil
    ),
]

#Preview("Inbox — populated (light)") {
    NotificationInboxView(model: makeModel(), onOpenURL: { _ in })
}

#Preview("Inbox — populated (dark)") {
    NotificationInboxView(model: makeModel(), onOpenURL: { _ in })
        .preferredColorScheme(.dark)
}

#Preview("Inbox — populated (XXL)") {
    NotificationInboxView(model: makeModel(), onOpenURL: { _ in })
        .dynamicTypeSize(.accessibility3)
}

#Preview("Inbox — empty") {
    NotificationInboxView(model: makeModel(notifications: [], unreadCount: 0), onOpenURL: { _ in })
}

#Preview("Inbox — mark all read saved") {
    NotificationInboxView(model: makeModel(claimState: .retained), onOpenURL: { _ in })
}

#Preview("Inbox — mark all read superseded (XXL)") {
    NotificationInboxView(
        model: makeModel(claimState: .supersededByNewerNotifications),
        onOpenURL: { _ in }
    )
    .dynamicTypeSize(.accessibility3)
}

#Preview("Inbox — mark all read gave up (dark)") {
    NotificationInboxView(model: makeModel(claimState: .abandoned), onOpenURL: { _ in })
        .preferredColorScheme(.dark)
}

#Preview("Inbox — offline, saved rows") {
    NotificationInboxView(
        model: makeModel(origin: .cache(failure: .offline)),
        onOpenURL: { _ in }
    )
}

#Preview("Inbox — couldn't refresh (XXL)") {
    NotificationInboxView(
        model: makeModel(origin: .cache(failure: .couldNotRefresh)),
        onOpenURL: { _ in }
    )
    .dynamicTypeSize(.accessibility3)
}

#Preview("Inbox — more to load") {
    NotificationInboxView(model: makeModel(nextCursor: "preview-page-2"), onOpenURL: { _ in })
}
#endif
