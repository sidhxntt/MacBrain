import AppKit
import SwiftUI

/// Copy, retry and rating. Quiet until the answer is the latest one, is
/// pointed at, or one of the buttons has the keyboard; VoiceOver always
/// finds them.
struct AnswerActionsBar: View {
    private enum Action: Hashable { case copy, retry, up, down }

    let messageID: UUID
    let isProminent: Bool
    @ObservedObject var support: AnswerSupportStore
    let copiedText: () -> String
    let onRetry: (() -> Void)?
    @FocusState private var focused: Action?
    @State private var hasCopied = false
    @State private var isWritingNote = false

    var body: some View {
        HStack(spacing: 2) {
            Button(hasCopied ? "Copied" : "Copy", systemImage: hasCopied ? "checkmark" : "doc.on.doc", action: copy)
                .help("Copy")
                .focused($focused, equals: .copy)
            if let onRetry {
                Button("Retry", systemImage: "arrow.clockwise", action: onRetry)
                    .help("Ask again")
                    .focused($focused, equals: .retry)
            }
            Button("Good answer", systemImage: rating == .up ? "hand.thumbsup.fill" : "hand.thumbsup") { rate(.up) }
                .help("Good answer. Saved on this Mac only.")
                .focused($focused, equals: .up)
                .accessibilityAddTraits(rating == .up ? .isSelected : [])
            Button("Bad answer", systemImage: rating == .down ? "hand.thumbsdown.fill" : "hand.thumbsdown") { rate(.down) }
                .help("Bad answer. Saved on this Mac only.")
                .focused($focused, equals: .down)
                .accessibilityAddTraits(rating == .down ? .isSelected : [])
                .popover(isPresented: $isWritingNote, arrowEdge: .bottom) {
                    AnswerNoteView(rating: rating ?? .down, note: support.feedback[messageID]?.note ?? "") { note in
                        support.setNote(note, for: messageID)
                        isWritingNote = false
                    }
                }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(AnswerActionStyle())
        .padding(.leading, -6)
        .opacity(isVisible ? 1 : 0)
        .task(id: hasCopied) {
            guard hasCopied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            hasCopied = false
        }
    }

    private var rating: AnswerFeedback.Rating? { support.feedback[messageID]?.rating }

    private var isVisible: Bool {
        isProminent || focused != nil || rating != nil || isWritingNote || hasCopied
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copiedText(), forType: .string)
        hasCopied = true
    }

    private func rate(_ rating: AnswerFeedback.Rating) {
        support.toggle(rating, for: messageID)
        isWritingNote = support.feedback[messageID] != nil
    }
}
