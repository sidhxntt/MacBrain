import SwiftUI

struct MacBrainWorkspaceView: View {
    static let showsCustomSidebarToggle = false

    let coordinator: AppCoordinator
    @ObservedObject private var workspaceStore: MainWorkspaceStore
    @ObservedObject private var chatStore: ChatStore
    @ObservedObject private var sourceLibrary: SourceLibraryStore
    @ObservedObject private var onboardingStore: OnboardingStore
    @ObservedObject private var readiness: ReadinessStore

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        _workspaceStore = ObservedObject(wrappedValue: coordinator.workspaceStore)
        _chatStore = ObservedObject(wrappedValue: coordinator.chatStore)
        _sourceLibrary = ObservedObject(wrappedValue: coordinator.sourceLibrary)
        _onboardingStore = ObservedObject(wrappedValue: coordinator.onboardingStore)
        _readiness = ObservedObject(wrappedValue: coordinator.readiness)
    }

    var body: some View {
        if onboardingStore.isPresented {
            MacBrainOnboardingView(
                store: onboardingStore,
                sourceLibrary: sourceLibrary,
                inferenceStore: coordinator.inferenceStore,
                readiness: coordinator.readiness,
                onFinish: openChat
            )
        } else {
            workspace
        }
    }

    private var workspace: some View {
        NavigationSplitView(columnVisibility: navigationSidebarVisibility) {
            MacBrainWorkspaceSidebar(
                selection: $workspaceStore.selection,
                chatStore: chatStore
            )
            .navigationSplitViewColumnWidth(
                min: DesktopSidebarMetrics.minimumWidth,
                ideal: DesktopSidebarMetrics.idealWidth,
                max: DesktopSidebarMetrics.maximumWidth
            )
        } detail: {
            NavigationStack {
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(SteadySidebar())
                    .background(Brand.black)
                    .toolbarBackground(Brand.black, for: .windowToolbar)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        VStack(spacing: 0) {
                            ModelChangeNoticeView(store: coordinator.inferenceStore)
                            BackgroundActivityList(
                                inferenceStore: coordinator.inferenceStore, sourceLibrary: sourceLibrary, isBar: true,
                                showsProgress: !showsLockedPage, isWaitingForIndex: !readiness.canAnswer
                            )
                        }
                    }
                    .toolbar {
                        toolbarContent
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    /// The locked page says how far everything is, and larger.
    private var showsLockedPage: Bool {
        workspaceStore.selection == .chats && chatStore.messages.isEmpty && !readiness.canAnswer
    }

    private func openChat(asking question: String?) {
        workspaceStore.selection = .chats
        guard let question else { return }
        if !chatStore.messages.isEmpty { chatStore.startNewChat() }
        chatStore.draft = question
        chatStore.startSendingDraft()
    }

    private var navigationSidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { workspaceStore.isNavigationSidebarVisible ? .all : .detailOnly },
            set: { visibility in
                workspaceStore.setNavigationSidebarVisible(visibility != .detailOnly)
            }
        )
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button("New Chat", systemImage: "plus") {
                workspaceStore.selection = .chats
                chatStore.startNewChat()
            }
            .buttonStyle(.brandIcon)
            .help("New chat")
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch workspaceStore.selection {
        case .chats:
            MacBrainChatWorkspaceView(
                chatStore: chatStore, sourceLibrary: sourceLibrary, inferenceStore: coordinator.inferenceStore,
                readiness: coordinator.readiness, contextSafeguards: coordinator.contextSafeguards
            )
        case .sources:
            MacBrainSourcesWorkspaceView(sourceLibrary: sourceLibrary)
        case .preferences:
            MacBrainPreferencesView(coordinator: coordinator)
        }
    }
}
