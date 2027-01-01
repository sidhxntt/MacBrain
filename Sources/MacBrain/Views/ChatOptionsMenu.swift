import SwiftUI

/// What can be done with the whole conversation.
struct ChatOptionsMenu: View {
    @ObservedObject var store: ChatStore
    @Binding var isConfirmingClear: Bool

    var body: some View {
        Menu("Chat options", systemImage: "ellipsis") {
            Button("Clear conversation…", systemImage: "trash", role: .destructive) { isConfirmingClear = true }
                .disabled(store.messages.isEmpty)
        }
        .labelStyle(.iconOnly)
        .menuIndicator(.hidden)
        .help("Chat options")
    }
}

extension View {
    /// Asks before the open conversation is cleared.
    func confirmsClearing(_ store: ChatStore, isPresented: Binding<Bool>) -> some View {
        confirmationDialog("Clear this conversation?", isPresented: isPresented, titleVisibility: .visible) {
            Button("Clear conversation", role: .destructive) {
                withAnimation(.easeInOut(duration: 0.30)) { store.clear() }
            }
        } message: {
            Text("Messages in this open chat will be removed. This cannot be undone.")
        }
    }
}
