import SwiftUI
import DesignSystem

/// The text-entry bar at the bottom of the Ask the Book sheet.
///
/// Shows a multi-line text field and a send button. The send button is
/// disabled while a question is in flight, the text field is empty, or the
/// question is longer than the route accepts; an over-long question says so
/// below the field before anything is sent (Invariant 11, `route.ts:46-49`).
struct AskInputBar: View {
    @Binding var text: String
    let isSending: Bool
    let canSend: Bool
    /// The trimmed question's length, as the route counts it.
    let length: Int
    let maxLength: Int
    let onSend: () -> Void

    @FocusState private var isFocused: Bool

    private var isTooLong: Bool { length > maxLength }

    var body: some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            HStack(alignment: .bottom, spacing: .cfSpacing8) {
                TextField("Ask a question…", text: $text, axis: .vertical)
                    .lineLimit(1...5)
                    .font(.cfBody)
                    .foregroundStyle(Color.cfLabel)
                    .focused($isFocused)
                    .submitLabel(.send)
                    .onSubmit {
                        if canSend { onSend() }
                    }
                    .accessibilityLabel("Question input field")
                    .accessibilityIdentifier("ask-input")

                sendButton
            }
            .padding(.horizontal, .cfSpacing12)
            .padding(.vertical, .cfSpacing8)
            .background(inputBackground, in: RoundedRectangle(cornerRadius: .cfRadius16))

            if isTooLong {
                Text("Questions can be up to \(maxLength) characters. This one has \(length).")
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfStateDanger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, .cfSpacing12)
                    .accessibilityIdentifier("ask-too-long")
            }
        }
        .padding(.horizontal, .cfSpacing16)
        .padding(.bottom, .cfSpacing8)
        .onAppear { isFocused = true }
    }

    private var sendButton: some View {
        Button {
            triggerHaptic()
            onSend()
        } label: {
            Group {
                if isSending {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .frame(width: 32, height: 32)
            .background(canSend ? Color.cfAccent : Color.cfSecondaryFill, in: Circle())
            .foregroundStyle(canSend ? Color.white : Color.cfTertiaryLabel)
        }
        .disabled(!canSend || isSending)
        .animation(.easeInOut(duration: 0.15), value: canSend)
        .accessibilityLabel("Send question")
        .accessibilityIdentifier("ask-send")
    }

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var inputBackground: some ShapeStyle {
        reduceTransparency
            ? AnyShapeStyle(Color.cfSecondaryBackground)
            : AnyShapeStyle(.regularMaterial)
    }

    private func triggerHaptic() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}
