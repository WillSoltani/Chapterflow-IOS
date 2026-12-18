import SwiftUI
import DesignSystem

/// Renders one Q&A exchange in the conversation thread.
///
/// The user's question appears right-aligned in an accent bubble.
/// The answer appears left-aligned in a neutral material card, with
/// tappable citation chips below it.
///
/// Long-pressing the answer card reveals a context menu to copy the answer
/// and share it with attribution. **Save to Notebook** appears only when a
/// caller passes `onSaveToNotebook`: the production sheet does so only when its
/// model holds the account's store (CL-055). When a save did not commit
/// (`saveFailed`), the answer says so and the action stays offered. A pinned
/// answer reads "Saved on this device": its journaled notebook write has no
/// server confirmation this app can read (V3-06), so it never claims the notebook.
///
/// Citation chips are buttons only when a caller can open that chapter
/// (`onJumpToChapter`); without one (a past thread of another book in Ask
/// history) the cited chapters are listed as plain text, never as a control
/// that does nothing.
struct AskMessageView: View {
    let message: AskMessage
    let isPinned: Bool
    let onJumpToChapter: ((Int) -> Void)?
    var onSaveToNotebook: ((AskMessage) -> Void)?
    var shareText: String?
    /// The last **Save to Notebook** of this answer did not commit.
    var saveFailed: Bool

    init(
        message: AskMessage,
        isPinned: Bool = false,
        onJumpToChapter: ((Int) -> Void)?,
        onSaveToNotebook: ((AskMessage) -> Void)? = nil,
        shareText: String? = nil,
        saveFailed: Bool = false
    ) {
        self.message = message
        self.isPinned = isPinned
        self.onJumpToChapter = onJumpToChapter
        self.onSaveToNotebook = onSaveToNotebook
        self.shareText = shareText
        self.saveFailed = saveFailed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            questionBubble
            answerCard
        }
        .padding(.horizontal, .cfSpacing16)
    }

    // MARK: - Question bubble

    private var questionBubble: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: .cfSpacing4) {
                if let context = message.selectionContext {
                    selectionContextLabel(context)
                }
                Text(message.question)
                    .font(.cfBody)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, .cfSpacing12)
                    .padding(.vertical, .cfSpacing8)
                    .background(Color.cfAccent, in: RoundedRectangle(cornerRadius: .cfRadius12, style: .continuous))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Your question: \(message.question)")
    }

    private func selectionContextLabel(_ context: String) -> some View {
        HStack(spacing: .cfSpacing4) {
            Image(systemName: "quote.opening")
                .font(.system(size: 10))
            Text(context.truncated(to: 60))
                .font(.cfCaption2)
                .lineLimit(1)
        }
        .foregroundStyle(Color.cfAccent.opacity(0.8))
        .padding(.horizontal, .cfSpacing8)
        .padding(.vertical, 3)
        .background(Color.cfAccent.opacity(0.1), in: Capsule())
    }

    // MARK: - Answer card

    private var answerCard: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            HStack(alignment: .top) {
                AskAnswerText(text: message.answer)
                Spacer(minLength: 0)
                if isPinned {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.cfAccent)
                        .padding(.top, 2)
                        // Journaled on this device (V3-06, OWNER_DECISIONS §K): the
                        // notebook write has no server acknowledgement this app can
                        // read, so the pin never claims the account's notebook.
                        .accessibilityLabel("Saved on this device")
                }
            }

            if !message.citations.isEmpty {
                citationsRow
            }

            if saveFailed {
                saveFailureLabel
            }
        }
        .padding(.cfSpacing16)
        .background(answerBackground, in: RoundedRectangle(cornerRadius: .cfRadius16, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ask-answer")
        .contextMenu { contextMenuItems }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if let save = onSaveToNotebook, !isPinned {
            Button {
                save(message)
            } label: {
                Label("Save to Notebook", systemImage: "bookmark")
            }
        }

        if let text = shareText {
            Button {
                #if os(iOS)
                UIPasteboard.general.string = text
                #endif
            } label: {
                Label("Copy Answer", systemImage: "doc.on.doc")
            }

            ShareLink(item: text) {
                Label("Share with Attribution", systemImage: "square.and.arrow.up")
            }
        }
    }

    /// A save that did not commit: nothing was kept, so the answer is not marked.
    private var saveFailureLabel: some View {
        Label("Not saved to Notebook. Try again from this answer's menu.", systemImage: "exclamationmark.circle")
            .font(.cf(.caption))
            .foregroundStyle(Color.cfStateDanger)
            .accessibilityIdentifier("ask-save-failed")
    }

    private var citationsRow: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            Text("Sources")
                .font(.cfCaption)
                .foregroundStyle(Color.cfSecondaryLabel)

            if let onJumpToChapter {
                FlowLayout(spacing: .cfSpacing6) {
                    ForEach(message.citations, id: \.self) { chapter in
                        CitationChipView(chapterNumber: chapter) {
                            onJumpToChapter(chapter)
                        }
                    }
                }
            } else {
                FlowLayout(spacing: .cfSpacing6) {
                    ForEach(message.citations, id: \.self) { chapter in
                        Text("Ch. \(chapter)")
                            .font(.cfCaption)
                            .foregroundStyle(Color.cfSecondaryLabel)
                    }
                }
            }
        }
    }

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var answerBackground: some ShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color.cfSecondaryBackground)
            : AnyShapeStyle(.regularMaterial)
    }
}

// MARK: - Flow layout for chips

/// A simple horizontal flow layout that wraps chips onto the next line.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let rows = computeRows(proposal: proposal, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        let rows = computeRows(proposal: ProposedViewSize(width: bounds.width, height: nil), subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                item.subview.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
                x += item.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct RowItem { let subview: LayoutSubview; let width: CGFloat }
    private struct Row { let items: [RowItem]; let height: CGFloat }

    private func computeRows(proposal: ProposedViewSize, subviews: Subviews) -> [Row] {
        let maxWidth = proposal.width ?? .infinity
        var rows: [Row] = []
        var currentItems: [RowItem] = []
        var currentWidth: CGFloat = 0
        var currentHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentWidth + size.width > maxWidth, !currentItems.isEmpty {
                rows.append(Row(items: currentItems, height: currentHeight))
                currentItems = []
                currentWidth = 0
                currentHeight = 0
            }
            currentItems.append(RowItem(subview: subview, width: size.width))
            currentWidth += size.width + spacing
            currentHeight = max(currentHeight, size.height)
        }
        if !currentItems.isEmpty {
            rows.append(Row(items: currentItems, height: currentHeight))
        }
        return rows
    }
}

// MARK: - Helpers

private extension String {
    func truncated(to length: Int) -> String {
        count <= length ? self : String(prefix(length)) + "…"
    }
}

private extension CGFloat {
    static let cfSpacing6: CGFloat = 6
}

#Preview("Ask — save failed") {
    AskMessageView(
        message: AskMessage(
            question: "What is the habit loop?",
            selectionContext: nil,
            answer: "A cue prompts a routine, followed by a reward.",
            citations: [1],
            isOnDeviceAnswer: false
        ),
        onJumpToChapter: { _ in },
        onSaveToNotebook: { _ in },
        saveFailed: true
    )
    .padding(.cfSpacing16)
}
