import SwiftUI

struct MacBrainWorkspaceView: View {
    static let showsCustomSidebarToggle = false

    let coordinator: AppCoordinator
    @ObservedObject private var workspaceStore: MainWorkspaceStore
    @ObservedObject private var chatStore: ChatStore
    @ObservedObject private var sourceLibrary: SourceLibraryStore
    @ObservedObject private var onboardingStore: OnboardingStore

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        _workspaceStore = ObservedObject(wrappedValue: coordinator.workspaceStore)
        _chatStore = ObservedObject(wrappedValue: coordinator.chatStore)
        _sourceLibrary = ObservedObject(wrappedValue: coordinator.sourceLibrary)
        _onboardingStore = ObservedObject(wrappedValue: coordinator.onboardingStore)
    }

    var body: some View {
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
                    .safeAreaInset(edge: .top, spacing: 0) {
                        ModelChangeNoticeView(store: coordinator.inferenceStore)
                    }
                    .toolbar {
                        toolbarContent
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: onboardingPresentation) {
            MacBrainOnboardingView(
                store: onboardingStore,
                sourceLibrary: sourceLibrary,
                inferenceStore: coordinator.inferenceStore
            )
            .interactiveDismissDisabled()
        }
    }

    private var onboardingPresentation: Binding<Bool> {
        Binding(
            get: { onboardingStore.isPresented },
            set: { _ in
                // Setup closes only through Finish or the explicit limited-context
                // action, both of which persist an intentional completion mode.
            }
        )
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
            .help("New chat")
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch workspaceStore.selection {
        case .chats:
            MacBrainChatWorkspaceView(
                chatStore: chatStore, sourceLibrary: sourceLibrary, contextSafeguards: coordinator.contextSafeguards
            )
        case .sources:
            MacBrainSourcesWorkspaceView(sourceLibrary: sourceLibrary)
        case .preferences:
            MacBrainPreferencesView(coordinator: coordinator)
        }
    }
}
