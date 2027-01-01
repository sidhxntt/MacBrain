import SwiftUI

/// What can be done with the whole conversation.
struct ChatOptionsMenu: View {
    @ObservedObject var store: ChatStore
    @Binding var isConfirmingClear: Bool

    var body: some View {
        BrandMenu("Chat options", systemImage: "ellipsis", items: [
            BrandMenuItem(
                title: "Clear conversation…", systemImage: "trash", role: .destructive,
                isDisabled: store.messages.isEmpty, action: { isConfirmingClear = true }
            ),
        ])
        .buttonStyle(.brandIcon)
        .help("Chat options")
    }
}

extension View {
    /// Asks before the open conversation is cleared.
    func confirmsClearing(_ store: ChatStore, isPresented: Binding<Bool>) -> some View {
        brandDialog(
            "Clear this conversation?",
            message: "Messages in this open chat will be removed. This cannot be undone.",
            isPresented: isPresented,
            confirm: "Clear", role: .destructive
        ) {
            withAnimation(.easeInOut(duration: 0.30)) { store.clear() }
        }
    }
}
