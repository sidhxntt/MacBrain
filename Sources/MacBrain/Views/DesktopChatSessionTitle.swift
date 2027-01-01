import SwiftUI

struct DesktopChatSessionTitle: View {
    let session: ChatSession
    @ObservedObject var chatStore: ChatStore
    @Binding var selection: MainWorkspaceSection
    @State private var draftTitle = ""
    @State private var isEditing = false
    @State private var isHovering = false
    @State private var isPreviewVisible = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if isEditing {
                TextField("Chat title", text: $draftTitle)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onSubmit(commit)
                    .onChange(of: isFocused) { _, focused in
                        if !focused { commit() }
                    }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Button {
                        openChat()
                    } label: {
                        DesktopScrollingChatTitle(
                            title: session.title,
                            isHovering: isHovering
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Rename", action: beginEditing)
                        Button(chatStore.isPinned(session) ? "Unpin" : "Pin") { chatStore.togglePinned(session) }
                        Button("Close") { chatStore.close(session) }
                        Button("Delete", role: .destructive) { chatStore.delete(session) }
                    }
                    .accessibilityLabel("Open chat \(session.title)")
                    .accessibilityHint("Use the context menu to rename")
                    .accessibilityAction(named: "Rename chat", beginEditing)

                    // Takes room only while pointed at, so the title has the
                    // whole row otherwise.
                    if isHovering { hoverActions }
                }
                .padding(.horizontal, 8)
                .frame(height: 28, alignment: .center)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? Color.accentColor.opacity(0.24) : Color.gray.opacity(isHovering ? 0.28 : 0))
                }
                .onHover(perform: updateHoverState)
                .animation(.easeInOut(duration: 0.28), value: isHovering)
                .listRowInsets(EdgeInsets())
                .popover(isPresented: $isPreviewVisible, arrowEdge: .leading) {
                    DesktopChatHoverPreview(session: session)
                }
            }
        }
    }

    private var hoverActions: some View {
        HStack(spacing: 8) {
            Button {
                chatStore.togglePinned(session)
            } label: {
                Image(systemName: chatStore.isPinned(session) ? "pin.slash" : "pin")
                    .rotationEffect(.degrees(-45))
            }
            .accessibilityLabel(chatStore.isPinned(session) ? "Unpin chat" : "Pin chat")
            .help(chatStore.isPinned(session) ? "Unpin chat" : "Pin chat")

            Button(role: .destructive) {
                chatStore.delete(session)
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("Delete chat")
            .help("Delete chat")
        }
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
    }

    private var isActive: Bool {
        selection == .chats && session.id == chatStore.activeSessionID
    }

    private func openChat() {
        chatStore.select(session)
        selection = .chats
    }

    private func beginEditing() {
        openChat()
        draftTitle = session.title
        isEditing = true
        isFocused = true
    }

    private func commit() {
        guard isEditing else { return }
        chatStore.rename(session, to: draftTitle)
        isEditing = false
    }

    private func updateHoverState(_ isHovering: Bool) {
        self.isHovering = isHovering
        isPreviewVisible = isHovering && ChatHoverPreviewPolicy.shouldShowPreview(for: session.title)
    }
}
