import SwiftUI

struct MacBrainChatWorkspaceView: View {
    @ObservedObject var chatStore: ChatStore
    @ObservedObject var sourceLibrary: SourceLibraryStore
    @ObservedObject var inferenceStore: InferenceStore
    @ObservedObject var readiness: ReadinessStore
    let contextSafeguards: ContextSafeguards
    @State private var isSourceManagerPresented = false
    @State private var isRenamingHeader = false
    @State private var headerTitleDraft = ""
    @FocusState private var isHeaderTitleFocused: Bool
    @State private var isConfirmingClear = false

    var body: some View {
        VStack(spacing: 0) {
            // A short look at launch is not worth a red page.
            if chatStore.messages.isEmpty, !readiness.canAnswer, inferenceStore.brain != .unknown {
                BrainLockedView(store: inferenceStore, readiness: readiness)
            } else {
                ChatConversationView(
                    store: chatStore,
                    questions: OnboardingPresentation.readySummary(
                        records: sourceLibrary.records, healthBySourceID: sourceLibrary.indexHealthBySourceID
                    ).exampleQuestions,
                    onConnectSources: sourceLibrary.hasLoaded && sourceLibrary.records.isEmpty
                        ? { isSourceManagerPresented = true } : nil
                )
            }

            ContextChipsView(safeguards: contextSafeguards)
                .frame(maxWidth: ChatLayout.readingWidth, alignment: .leading)

            Group {
                if readiness.canAnswer {
                    ChatComposer(
                        store: chatStore,
                        safeguards: contextSafeguards,
                        onManageSources: { isSourceManagerPresented = true }
                    )
                } else {
                    BrainLockedComposer(store: inferenceStore, readiness: readiness)
                }
            }
            // Lines the field up with the text above it.
            .frame(maxWidth: ChatLayout.readingWidth + 24)
        }
        .task { await inferenceStore.watchForBrain() }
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
