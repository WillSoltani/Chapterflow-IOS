import SwiftUI
import DesignSystem

/// One reflection in the chapter reflections part.
///
/// States what the app knows about the reflection in words (never by colour
/// alone): saved, sent but not yet confirmed, not saved yet, or not saved with
/// the reason. Cached AI feedback is shown only when the history item carries
/// it (invariant 4). The control to ask for feedback is not part of the row:
/// ``ReflectionsView`` draws it beside a saved row, and only with the OD-09
/// consent, because it sends the text to an AI processor (V2-14).
struct ReflectionRowView: View {

    let row: ReflectionRow

    var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            statusLine
            Text(row.text)
                .font(.cf(.body))
                .foregroundStyle(Color.cfLabel)
                .fixedSize(horizontal: false, vertical: true)
            if let feedback = row.feedbackText {
                feedbackBubble(feedback)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing12)
        .background(Color.cfBackground, in: RoundedRectangle(cornerRadius: .cfRadius8))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Status

    private var statusLine: some View {
        VStack(alignment: .leading, spacing: .cfSpacing2) {
            Label(Self.statusTitle(row.status), systemImage: Self.statusSymbol(row.status))
                .font(.cf(.caption))
                .foregroundStyle(Self.statusColor(row.status))
            if case .notSaved(let reason) = row.status {
                Text(reason)
                    .font(.cf(.caption))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The words each status is shown with.
    static func statusTitle(_ status: ReflectionRowStatus) -> String {
        switch status {
        case .saved: String(localized: "Saved")
        case .sentUnconfirmed: String(localized: "Sent, not yet confirmed")
        case .notSavedYet: String(localized: "Not saved yet")
        case .notSaved: String(localized: "Not saved")
        }
    }

    private static func statusSymbol(_ status: ReflectionRowStatus) -> String {
        switch status {
        case .saved: "checkmark.circle"
        case .sentUnconfirmed: "clock"
        case .notSavedYet: "arrow.triangle.2.circlepath"
        case .notSaved: "exclamationmark.circle"
        }
    }

    private static func statusColor(_ status: ReflectionRowStatus) -> Color {
        switch status {
        case .saved: Color.cfSecondaryLabel
        case .sentUnconfirmed, .notSavedYet: Color.cfStateWarning
        case .notSaved: Color.cfStateDanger
        }
    }

    // MARK: - Feedback

    private func feedbackBubble(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Label("AI reflection", systemImage: "sparkles")
                .font(.cf(.caption))
                .foregroundStyle(Color.cfAccent)
            Text(text)
                .font(.cf(.callout))
                .foregroundStyle(Color.cfSecondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.cfSpacing12)
        .background(Color.cfAccent.opacity(0.07), in: RoundedRectangle(cornerRadius: .cfRadius8))
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Saved, with feedback", traits: .sizeThatFitsLayout) {
    ReflectionRowView(row: ReflectionRow(server: .preview(
        text: "I want to apply this to my morning routine, right after coffee.",
        feedbackText: "Linking a new habit to an existing cue is one of the most reliable strategies from this chapter."
    )))
    .padding()
}

#Preview("Sent, not yet confirmed", traits: .sizeThatFitsLayout) {
    ReflectionRowView(row: ReflectionRow(local: PendingReflectionItem(
        bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2",
        text: "I stack the cue onto brushing my teeth every night.", syncState: .sent
    )))
    .padding()
}

#Preview("Not saved yet", traits: .sizeThatFitsLayout) {
    ReflectionRowView(row: ReflectionRow(local: PendingReflectionItem(
        bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2",
        text: "Written while offline; it is sent on the next load."
    )))
    .padding()
}

#Preview("Not saved, refused", traits: .sizeThatFitsLayout) {
    ReflectionRowView(row: ReflectionRow(local: PendingReflectionItem(
        bookId: "atomic-habits", chapterN: 3, exampleId: "ex-cue-2",
        text: "Written for a chapter that is now locked.", syncState: .rejected,
        rejection: ReflectionSaveRejection(code: "chapter_locked", message: "This chapter is locked.")
    )))
    .padding()
    .preferredColorScheme(.dark)
}
#endif
