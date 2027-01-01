import SwiftUI

struct MacBrainChatWorkspaceView: View {
    @ObservedObject var chatStore: ChatStore
    @ObservedObject var sourceLibrary: SourceLibraryStore
    let contextSafeguards: ContextSafeguards
    @State private var isSourceManagerPresented = false
    @State private var isRenamingHeader = false
    @State private var headerTitleDraft = ""
    @FocusState private var isHeaderTitleFocused: Bool
    @State private var isConfirmingClear = false

    var body: some View {
        VStack(spacing: 0) {
            ChatConversationView(store: chatStore)

            ContextChipsView(safeguards: contextSafeguards)
                .frame(maxWidth: ChatLayout.readingWidth, alignment: .leading)

            ChatComposer(
                store: chatStore,
                safeguards: contextSafeguards,
                onManageSources: { isSourceManagerPresented = true }
            )
            // Lines the field up with the text above it.
            .frame(maxWidth: ChatLayout.readingWidth + 24)
        }
        .navigationTitle(isRenamingHeader ? "" : chatStore.currentTitle)
        .toolbar {
            if isRenamingHeader {
                ToolbarItem(placement: .navigation) {
                    TextField("Chat title", text: $headerTitleDraft)
                        .textFieldStyle(.plain)
                        .font(.headline)
                        .padding(.leading, 12)
                        .frame(width: 240, alignment: .leading)
                        .focused($isHeaderTitleFocused)
                        .onSubmit(commitHeaderRename)
                        .onChange(of: headerTitleDraft) { _, newTitle in
                            guard !newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                            chatStore.renameCurrentChat(to: newTitle)
                        }
                        .onChange(of: isHeaderTitleFocused) { _, focused in
                            if !focused { commitHeaderRename() }
                        }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                ChatOptionsMenu(store: chatStore, isConfirmingClear: $isConfirmingClear)
            }
        }
        .background {
            DesktopChatHeaderRenameMonitor(title: chatStore.currentTitle, onRename: beginHeaderRename)
        }
        .sheet(isPresented: $isSourceManagerPresented) {
            SourceManagerView(store: sourceLibrary)
        }
        .confirmsClearing(chatStore, isPresented: $isConfirmingClear)
    }

    private func beginHeaderRename() {
        guard !isRenamingHeader else { return }
        headerTitleDraft = chatStore.currentTitle
        isRenamingHeader = true
        isHeaderTitleFocused = true
    }

    private func commitHeaderRename() {
        guard isRenamingHeader else { return }
        chatStore.renameCurrentChat(to: headerTitleDraft)
        isRenamingHeader = false
    }
}
