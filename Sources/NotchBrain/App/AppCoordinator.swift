import AppKit
import Foundation
import os

@MainActor
final class AppCoordinator {
    private let logger = Logger(subsystem: "com.macbrain.app", category: "lifecycle")
    let sourceLibrary: SourceLibraryStore
    let chatStore: ChatStore
    let memoryStore: MemoryStore
    let inferenceStore: InferenceStore
    let onboardingStore: OnboardingStore
    let contextSafeguards = ContextSafeguards()
    let workspaceStore = MainWorkspaceStore()
    private(set) var sidebarController: SidebarPanelController?
    private(set) var activationBarController: ActivationBarController?

    init(
        sourceLibrary: SourceLibraryStore? = nil,
        inferenceStore: InferenceStore? = nil,
        onboardingStore: OnboardingStore? = nil
    ) {
        self.onboardingStore = onboardingStore ?? OnboardingStore()
        let sessionDatabase = try? NotchBrainDatabase()
        self.sourceLibrary = sourceLibrary ?? SourceLibraryStore(
            repository: LocalSourceRepository(database: sessionDatabase),
            database: sessionDatabase
        )
        let configuredInferenceStore = inferenceStore ?? InferenceStore()
        self.inferenceStore = configuredInferenceStore
        let sessionRepository = sessionDatabase.map(LocalChatSessionRepository.init)
        self.memoryStore = MemoryStore(repository: sessionDatabase.map(LocalMemoryRepository.init) ?? UnavailableMemoryRepository())
        let responseCache: any ResponseCaching = sessionDatabase.map(LocalResponseCache.init) ?? InMemoryResponseCache()
        let streamingResponder = StreamingChatResponder(
            provider: configuredInferenceStore.provider,
            repository: self.sourceLibrary.repository,
            selectedModel: { configuredInferenceStore.selectedChatModel },
            selectedEmbeddingModel: { configuredInferenceStore.selectedEmbeddingModel },
            fallback: LocalKnowledgeResponder(repository: self.sourceLibrary.repository),
            queryPlanner: LocalQueryPlanner(),
            connectorQueryService: ConnectorQueryService(
                repository: self.sourceLibrary.repository
            ),
            // The selected chat model labels each question personal or
            // general in front of the rule gate.
            intentClassifier: (configuredInferenceStore.provider as? OllamaProvider)
                .map { OllamaQuestionIntentClassifier(client: $0.client) }
        )
        self.chatStore = ChatStore(
            responder: ResponseCachingResponder(
                upstream: streamingResponder,
                cache: responseCache,
                sourceRevisionProvider: self.sourceLibrary.repository,
                selectedModel: { configuredInferenceStore.selectedChatModel },
                selectedEmbeddingModel: { configuredInferenceStore.selectedEmbeddingModel }
            ),
            sessionRepository: sessionRepository,
            contextSafeguards: contextSafeguards
        )
    }

    func start() {
        logger.info("Application launched")
        // A run that died while reading a locked browser database leaves its
        // private copy behind. Remove it now rather than at the first sync.
        Task.detached(priority: .utility) {
            LocalSQLiteAccess.removeAbandonedSnapshots()
        }
        sourceLibrary.configureAutomaticIndexing(
            using: inferenceStore.provider,
            selectedEmbeddingModel: { [inferenceStore] in inferenceStore.selectedEmbeddingModel }
        )
        let sidebar = SidebarPanelController(
            sourceLibrary: sourceLibrary,
            chatStore: chatStore,
            contextSafeguards: contextSafeguards
        )
        let activationBar = ActivationBarController { [weak self] in
            self?.openSidebar()
        }

        sidebar.onHide = { [weak self, weak activationBar] in
            guard self?.workspaceStore.isSidebarEnabled == true else { return }
            activationBar?.show()
        }
        sidebarController = sidebar
        activationBarController = activationBar
        Task { @MainActor [sourceLibrary] in
            await Task.yield()
            do {
                try await sourceLibrary.repository.bootstrap()
            } catch {
                sourceLibrary.alertMessage = "NotchBrain could not prepare connected sources: \(error.localizedDescription)"
            }
            await sourceLibrary.reload()
            await chatStore.restorePersistedSessions()
            await memoryStore.reload()
            await inferenceStore.refresh()
            await sourceLibrary.startAutomaticRefreshAndWait()
        }
    }

    func stop() async {
        await sourceLibrary.stopAutomaticRefreshAndWait()
        activationBarController?.hide()
        sidebarController?.hide(notify: false)
        logger.info("Application stopped")
    }

    func openSidebar() {
        workspaceStore.enableSidebar()
        activationBarController?.hide()
        sidebarController?.focus()
    }
}
