import SwiftUI

/// A closed chat, kept until it is opened again or deleted.
struct ClosedChatRow: View {
    let session: ChatSession
    @ObservedObject var chatStore: ChatStore
    @Binding var selection: MainWorkspaceSection

    var body: some View {
        Button(action: reopen) {
            Text(session.title)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .listRowInsets(EdgeInsets())
        .help(session.title)
        .accessibilityLabel("Reopen chat \(session.title)")
        .contextMenu {
            Button("Reopen", action: reopen)
            Button("Delete", role: .destructive) { chatStore.delete(session) }
            Divider()
            Button("Delete all closed chats", role: .destructive, action: chatStore.clearHistory)
        }
    }

    private func reopen() {
        chatStore.restore(session)
        selection = .chats
    }
}
