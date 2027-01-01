import SwiftUI

struct AnswerNoteView: View {
    let rating: AnswerFeedback.Rating
    @State var note: String
    let onSave: (String) -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(rating == .up ? "What was good about it?" : "What was wrong?")
                .font(.headline)
            TextField("Note", text: $note, prompt: Text("Optional"), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .focused($isFocused)
                .onSubmit(save)
            HStack {
                Text("Stays on this Mac")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 280)
        .onAppear { isFocused = true }
    }

    private func save() { onSave(note) }
}
