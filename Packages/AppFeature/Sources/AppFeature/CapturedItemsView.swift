import DesignSystem
import Persistence
import SwiftUI

// MARK: - CapturedItemsView

/// Everything the Share and Action extensions captured, and the exact standing
/// of each one.
///
/// The screen exists because holding a capture back is only honest if the
/// reader can SEE it held. A capture waiting for another account, a capture no
/// account could be named for, and a capture whose import was refused are three
/// different facts, and each is stated as itself with the action — if any — that
/// resolves it.
///
/// Nothing here claims a destination the app has not reached. A capture listed
/// under "In your captures" was read back out of this account's own store after
/// it was written; a capture under any other heading is still in the share
/// sheet's outbox and says so.
struct CapturedItemsView: View {

    /// What the last drain measured. `nil` means no drain has run yet this
    /// launch — not that the outbox is empty.
    let summary: CaptureImportSummary?
    /// The captures this account holds, newest first.
    let captures: [ImportedCapture]
    /// Which of ``captures`` the server is recorded to hold. A capture is "in
    /// your account" only once its upload was confirmed; otherwise it is "on
    /// this device" — which is also what an empty set says, and it is true.
    let inAccountIDs: Set<String>
    /// Whether an account is signed in to import into at all.
    let hasSignedInAccount: Bool
    let onPlaceConfirmed: (String) -> Void
    /// Drops one capture the reader no longer wants. The ONLY thing in the app
    /// that deletes a capture, and the only way to make room in a full inbox.
    let onRemove: (String) -> Void
    let onRetry: () -> Void
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Captures")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: onDone).fontWeight(.semibold)
                    }
                }
        }
    }

    /// Which of the four top-level bodies the screen is showing.
    ///
    /// A named value rather than a chain of `if`s inside the `ViewBuilder`
    /// because the choice IS the behaviour, and a `ViewBuilder` branch can only
    /// be checked by rendering. The held groups below were pinned this way from
    /// the start (`HeldCaptureGroup.grouped`); ``loading`` had nothing but its
    /// source to vouch for it, so a refactor that collapsed "not looked yet"
    /// into "nothing there" — the exact failure this whole seam exists to
    /// refuse — would have passed every test in the package.
    enum Phase: String, Equatable, CaseIterable {
        /// No drain has run yet. Not an empty outbox: nothing has been read.
        case loading
        /// The shared area could not be opened, and this account holds nothing
        /// to show beside that fact.
        case unreachable
        /// A drain ran, read everything, and there was nothing.
        case empty
        /// Something to show: captures held by this account, held rows, or
        /// quarantined ones.
        case list
    }

    /// The phase for one pair of observations.
    ///
    /// Total and pure, so every branch — `loading` included — is drivable
    /// without a renderer.
    static func phase(summary: CaptureImportSummary?, hasCaptures: Bool) -> Phase {
        guard let summary else { return .loading }
        if summary.sharedStorageIsUnavailable, !hasCaptures { return .unreachable }
        if !hasCaptures, !summary.needsAttention { return .empty }
        return .list
    }

    private var phase: Phase {
        Self.phase(summary: summary, hasCaptures: !captures.isEmpty)
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            loadingBody
        case .unreachable:
            unreachableBody
        case .empty:
            emptyBody
        case .list:
            List {
                if !captures.isEmpty { capturesSection }
                if summary?.sharedStorageIsUnavailable == true { unreachableSection }
                ForEach(HeldCaptureGroup.grouped(summary?.held ?? [])) { group in
                    heldSection(group)
                }
                if let summary, summary.quarantinedRowCount > 0 || summary.payloadIsUnreadable {
                    quarantineSection(summary)
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
        }
    }

    // MARK: - Shared storage unreachable

    /// The state that says "we could not look", and never "there is nothing".
    ///
    /// Reading the outbox through a container this process cannot open returns
    /// no rows for the same reason an empty one does. Showing ``emptyBody`` for
    /// it told a reader "Nothing captured yet" minutes after the share sheet
    /// told them "Saved" — the unknown-as-empty failure the whole import seam
    /// is built to refuse. Nothing was read, so nothing is claimed, and the
    /// only offer is to look again.
    private var unreachableBody: some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: "questionmark.folder")
                .font(.cfTitle1)
                .foregroundStyle(Color.cfContentTertiary)
            Text("Can't check your saved items")
                .font(.cfHeadline)
            Text(Self.unreachableExplanation)
                .font(.cfFootnote)
                .foregroundStyle(Color.cfContentSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, .cfSpacing32)
            Button("Try Again", action: onRetry)
                .font(.cfFootnote.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The same fact, beside captures this account already holds.
    private var unreachableSection: some View {
        Section {
            Label {
                Text("Can't check your saved items").font(.cfFootnote)
            } icon: {
                Image(systemName: "questionmark.folder")
            }
            Button("Try Again", action: onRetry)
                .font(.cfFootnote.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
        } header: {
            Text("Not checked")
        } footer: {
            Text(Self.unreachableExplanation)
        }
    }

    /// Says what was observed — the shared area could not be opened — and stops
    /// short of any claim about what is in it.
    private static let unreachableExplanation: LocalizedStringKey =
        "ChapterFlow couldn't open the shared area the Share sheet saves into, so it doesn't know whether anything is waiting there. Nothing was changed or removed."

    // MARK: - Loading

    /// Before the first drain. It says what it knows — nothing yet — rather
    /// than drawing an empty list that would read as "you have no captures".
    private var loadingBody: some View {
        VStack(spacing: .cfSpacing12) {
            ProgressView()
            Text("Checking what you saved to ChapterFlow…")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfContentSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Empty

    private var emptyBody: some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: "tray")
                .font(.cfTitle1)
                .foregroundStyle(Color.cfContentTertiary)
            Text("Nothing captured yet")
                .font(.cfHeadline)
            Text("Share text or a link to ChapterFlow from any app, and it will be waiting here the next time you open it.")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfContentSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, .cfSpacing32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Imported

    private var capturesSection: some View {
        Section {
            ForEach(captures) { capture in
                CapturedItemRow(
                    kind: capture.kind,
                    text: capture.text,
                    userNote: capture.userNote,
                    sourceTitle: capture.sourceTitle,
                    capturedAt: capture.capturedAt,
                    accountState: CaptureAccountState(captureID: capture.id, inAccountIDs: inAccountIDs)
                )
            }
            // The only delete in the surface, and it is the reader's.
            // Without it this list was append-only under a ceiling that refuses
            // rather than evicts — correct — but with no way to make room, so a
            // full inbox turned the "Try Again" below into a control that could
            // never once succeed. `.onDelete` also gives VoiceOver the standard
            // delete action, so the affordance is not swipe-only.
            .onDelete { offsets in
                for index in offsets where captures.indices.contains(index) {
                    onRemove(captures[index].id)
                }
            }
        } header: {
            Text("In your captures")
        } footer: {
            // Says where they are, and stops. Filing a capture into a specific
            // book needs a book and a chapter the capture does not carry, and
            // that decision (D2-NOTEBOOK-SCOPE) is not made — so nothing here
            // offers it, and nothing here implies it happened.
            Text("Held on this device under your account. ChapterFlow can't file a capture into a book yet, so these stay here until it can. Swipe one away to remove it.")
        }
    }

    // MARK: - Held

    @ViewBuilder
    private func heldSection(_ group: HeldCaptureGroup) -> some View {
        Section {
            // A held capture always needs to be COUNTED and explained. Its
            // words are a separate question, and one this screen used not to
            // ask at all: every group rendered its text and its source title,
            // including "Saved under another account" — which is the app
            // reading somebody else's passage out to whoever is signed in now.
            // See ``HeldCapture/mayShowContent``.
            if group.showsCapturedContent {
                ForEach(group.captures) { held in
                    VStack(alignment: .leading, spacing: .cfSpacing8) {
                        CapturedItemRow(
                            kind: held.kind,
                            text: held.text,
                            userNote: nil,
                            sourceTitle: held.sourceTitle,
                            capturedAt: held.capturedAt
                        )
                        if held.awaitsConfirmation, hasSignedInAccount {
                            Button("Add to this account") { onPlaceConfirmed(held.id) }
                                .font(.cfFootnote.weight(.semibold))
                                .frame(minWidth: 44, minHeight: 44)
                                .accessibilityHint("Files this capture into the account signed in now.")
                        }
                    }
                }
            } else {
                withheldRow(group)
            }
            if group.isRetryable {
                Button("Try Again", action: onRetry)
                    .font(.cfFootnote.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
            }
        } header: {
            Text(group.title)
        } footer: {
            Text(group.explanation)
        }
    }

    /// A withheld group: how many, and why their words are not on screen.
    ///
    /// The count is the whole point of holding a row rather than dropping it —
    /// the reader still learns the capture exists, still gets the reason, and
    /// still gets the retry where one means anything. What they do not get is
    /// somebody else's passage, link or question.
    private func withheldRow(_ group: HeldCaptureGroup) -> some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: "eye.slash")
                .font(.cfFootnote)
                .foregroundStyle(Color.cfContentSecondary)
                .frame(width: .cfSpacing20)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text("^[\(group.captures.count) capture](inflect: true) waiting")
                    .font(.cfBody)
                Text(Self.withheldExplanation)
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfContentSecondary)
            }
        }
        .padding(.vertical, .cfSpacing4)
        .accessibilityElement(children: .combine)
    }

    /// Says that the omission is deliberate. Without it a count with no rows
    /// under it reads as captures that arrived empty, which would be its own
    /// false statement.
    private static let withheldExplanation: LocalizedStringKey =
        "ChapterFlow only shows what a capture says to the account it belongs to, so these are counted here and nothing more."

    // MARK: - Quarantine

    /// Rows this build could not read. Counted and explained rather than
    /// deleted: they are somebody's captures, and an app that cannot understand
    /// one has no business destroying it.
    private func quarantineSection(_ summary: CaptureImportSummary) -> some View {
        Section {
            // Built as Text so the string stays a LocalizedStringKey: the
            // `Label(_:systemImage:)` String overload would ship the inflection
            // markup to the reader verbatim.
            Label {
                Text(quarantineMessage(summary)).font(.cfFootnote)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        } header: {
            Text("Kept, not readable")
        } footer: {
            Text("This version of ChapterFlow doesn't recognise them. They're left exactly as they are — nothing was deleted — and a later version may be able to open them.")
        }
    }

    /// Counts what can be counted and says so; an unwalkable payload has no
    /// count to give, and claiming one would be inventing it.
    private func quarantineMessage(_ summary: CaptureImportSummary) -> LocalizedStringKey {
        summary.payloadIsUnreadable
            ? "Some saved items can't be read"
            : "^[\(summary.quarantinedRowCount) saved item](inflect: true) can't be read"
    }

    /// The sentence from the timed receipt. Attention banners stay on screen.
    static func receiptAnnouncement(for summary: CaptureImportSummary) -> String? {
        guard !summary.needsAttention, summary.importedCount > 0 else { return nil }
        let text = AttributedString(localized: "^[\(summary.importedCount) capture](inflect: true) saved to ChapterFlow")
        return String(text.characters)
    }
}

// MARK: - CapturedItemRow

/// One capture, in the same shape whether it was imported or is still held.
private struct CapturedItemRow: View {
    let kind: PendingExtensionItem.Kind
    let text: String
    let userNote: String?
    let sourceTitle: String?
    let capturedAt: Date
    /// Imported captures only; a held row is in neither place yet.
    var accountState: CaptureAccountState?

    var body: some View {
        HStack(alignment: .top, spacing: .cfSpacing12) {
            Image(systemName: symbol)
                .font(.cfFootnote)
                .foregroundStyle(Color.cfContentSecondary)
                .frame(width: .cfSpacing20)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                if let sourceTitle, !sourceTitle.isEmpty {
                    Text(sourceTitle)
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfContentSecondary)
                        .lineLimit(1)
                }
                Text(text)
                    .font(.cfBody)
                    .lineLimit(4)
                if let userNote, !userNote.isEmpty {
                    Text(userNote)
                        .font(.cfFootnote)
                        .foregroundStyle(Color.cfContentSecondary)
                        .lineLimit(3)
                }
                Text(capturedAt, format: .relative(presentation: .named))
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfContentTertiary)
                if let accountState {
                    Label(Self.place(accountState), systemImage: accountState == .inAccount ? "checkmark.icloud" : "iphone")
                        .font(.cf(.caption))
                        .foregroundStyle(Color.cfContentTertiary)
                }
            }
        }
        .padding(.vertical, .cfSpacing4)
        .accessibilityElement(children: .combine)
    }

    /// Says where the capture is and no further: in the account only after
    /// the server confirmed its upload.
    private static func place(_ state: CaptureAccountState) -> LocalizedStringKey {
        switch state {
        case .inAccount: return "In your account"
        case .onThisDevice: return "On this device"
        }
    }

    private var symbol: String {
        switch kind {
        case .text: return "text.quote"
        case .link: return "link"
        case .askQuery: return "questionmark.bubble"
        }
    }
}

// MARK: - HeldCaptureGroup

/// Held captures gathered under the one sentence that explains all of them.
///
/// Grouped by reason rather than listed flat because the reason IS the
/// information: a reader looking at a held capture needs to know whether to
/// sign in, to wait, to choose, or to retry, and those are four different
/// answers.
struct HeldCaptureGroup: Identifiable {

    enum Kind: String, CaseIterable {
        case signedOut
        /// A session exists but its account is not open on this device yet.
        /// Its own state because the sentence that fits ``signedOut`` — sign in
        /// and these get filed — is false here and never stops being false.
        case accountNotReady
        /// The account's scope closed while the drain was running.
        case interrupted
        case otherAccount
        case unattributed
        case failed
        /// Imported and confirmed, but the staged row could not be dropped.
        /// Its own group because it is the opposite fact from ``failed``: the
        /// capture IS saved, and saying "couldn't file this" about it would be
        /// the false statement running the other way.
        case stillClearing
    }

    let id: String
    let title: LocalizedStringKey
    let explanation: LocalizedStringKey
    let captures: [HeldCapture]
    let isRetryable: Bool
    /// Whether this group's captures may have their words shown to whoever is
    /// looking now. Read from the members rather than from the ``Kind``, and
    /// with `allSatisfy` rather than `contains`, so the safe answer is the one
    /// a disagreement produces. See ``HeldCapture/mayShowContent``.
    let showsCapturedContent: Bool

    static func grouped(_ held: [HeldCapture]) -> [HeldCaptureGroup] {
        Kind.allCases.compactMap { kind in
            let members = held.filter { classify($0) == kind }
            guard !members.isEmpty else { return nil }
            return HeldCaptureGroup(
                id: kind.rawValue,
                title: title(kind),
                explanation: explanation(kind, members),
                captures: members,
                isRetryable: members.contains(where: \.isRetryable),
                showsCapturedContent: members.allSatisfy(\.mayShowContent)
            )
        }
    }

    private static func classify(_ held: HeldCapture) -> Kind {
        switch held.reason {
        case .noSignedInAccount: return .signedOut
        case .accountNotReady: return .accountNotReady
        case .scopeClosedMidDrain: return .interrupted
        case .capturedForAnotherAccount: return .otherAccount
        case .unattributed: return .unattributed
        case .importFailed: return .failed
        case .clearFailed: return .stillClearing
        }
    }

    private static func title(_ kind: Kind) -> LocalizedStringKey {
        switch kind {
        case .signedOut: return "Waiting for you to sign in"
        case .accountNotReady: return "Waiting for your account to open"
        case .interrupted: return "Stopped part way"
        case .otherAccount: return "Saved under another account"
        case .unattributed: return "Where should these go?"
        case .failed: return "Not filed yet"
        case .stillClearing: return "Saved, still clearing"
        }
    }

    private static func explanation(_ kind: Kind, _ members: [HeldCapture]) -> LocalizedStringKey {
        if kind == .failed { return failureExplanation(members) }
        switch kind {
        case .signedOut:
            return "These are still on this device. Sign in and ChapterFlow will file them into your account."
        case .accountNotReady:
            // States the observation and nothing past it. Telling this reader
            // to sign in was the bug: their session can be perfectly valid
            // while the account fails to open, and the instruction would then
            // never come true.
            return "ChapterFlow hasn't finished opening your account on this device, so it hasn't filed these yet. They're still here, and it will try again."
        case .interrupted:
            return "Your account changed while ChapterFlow was filing these, so it stopped rather than put them in the wrong place. Nothing was lost — trying again picks up the same items."
        case .otherAccount:
            return "These were captured while a different account was signed in. They stay with that account and will be filed the next time it opens ChapterFlow here."
        case .unattributed:
            return "ChapterFlow couldn't tell which account was signed in when these were captured, so it won't guess. Add one to the account signed in now, or leave it and decide later."
        case .failed:
            return failureExplanation(members)
        case .stillClearing:
            return "These are in your captures. ChapterFlow hasn't been able to clear them from the share queue yet and will try again — they won't be added twice."
        }
    }

    /// The sentence a refused import gets, read from the refusals themselves.
    ///
    /// One sentence for every failure was wrong in both directions. It said
    /// "trying again picks up the same item" over a FULL inbox, where trying
    /// again could not work until the reader made room and nothing told them
    /// they could — and over an UNREADABLE one, where it could not work at all
    /// and the button is now correctly absent (``HeldCapture/isRetryable``).
    /// A mixed group keeps the general sentence: it has at least one member a
    /// plain retry can still resolve.
    private static func failureExplanation(_ members: [HeldCapture]) -> LocalizedStringKey {
        let failures = members.compactMap { member -> CaptureImportFailure? in
            guard case .importFailed(let failure) = member.reason else { return nil }
            return failure
        }
        guard !failures.isEmpty else { return generalFailureExplanation }
        if failures.allSatisfy({ $0 == .inboxFull || $0 == .inboxTooLarge }) {
            return "Your captures are full, so ChapterFlow left these exactly as they were — nothing was lost. Remove a few items from your captures above to make room, then try again."
        }
        if failures.allSatisfy({ $0 == .inboxUnreadable }) {
            return "ChapterFlow can't read the captures already saved to this account on this device, so it won't write over them. These are still here, exactly as they were, and nothing was deleted."
        }
        return generalFailureExplanation
    }

    /// Computed rather than stored: ``HeldCaptureGroup`` carries no actor
    /// isolation, and `LocalizedStringKey` is not `Sendable`.
    private static var generalFailureExplanation: LocalizedStringKey {
        "ChapterFlow couldn't file these yet, so it left them exactly as they were. Nothing was lost and nothing was duplicated — trying again picks up the same item."
    }
}

// MARK: - Presentation

extension View {

    /// Mounts the captures banner and the screen it opens. Lives here, not in
    /// `AppRootView` (at its 600-line ceiling): banner and screen are one surface.
    @MainActor
    func capturesSurface(model: AppModel) -> some View {
        overlay(alignment: .top) {
            if let summary = model.captureImport, model.showCaptureBanner {
                ExtensionInboxBanner(summary: summary) {
                    model.showCaptureBanner = false
                    model.showCapturedItems = true
                }
                .cfAnnouncement(CapturedItemsView.receiptAnnouncement(for: summary))
                .padding(.top, .cfSpacing8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task {
                    // A receipt fades; a request does not. See
                    // `AppModel.showCaptureBanner`.
                    guard !summary.needsAttention else { return }
                    try? await Task.sleep(for: .seconds(5))
                    withAnimation(.spring) { model.showCaptureBanner = false }
                }
            }
        }
        .animation(.spring, value: model.showCaptureBanner)
        .sheet(isPresented: Binding(
            get: { model.showCapturedItems },
            set: { model.showCapturedItems = $0 }
        )) {
            CapturedItemsView(
                summary: model.captureImport,
                captures: model.capturedItems,
                inAccountIDs: model.capturesInAccount,
                hasSignedInAccount: model.hasActiveMatchingSessionScope,
                onPlaceConfirmed: { id in Task { await model.placeConfirmedCapture(id: id) } },
                onRemove: { id in model.removeImportedCapture(id: id) },
                onRetry: { Task { await model.retryHeldCaptures() } },
                onDone: { model.showCapturedItems = false }
            )
        }
    }
}
