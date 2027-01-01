import AppKit
import Combine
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
    private var contactNameUpdates: AnyCancellable?
    private(set) var sidebarController: SidebarPanelController?
    private(set) var activationBarController: ActivationBarController?

    init(
        sourceLibrary: SourceLibraryStore? = nil,
        inferenceStore: InferenceStore? = nil,
        onboardingStore: OnboardingStore? = nil
    ) {
        self.onboardingStore = onboardingStore ?? OnboardingStore()
        let sessionDatabase = try? MacBrainDatabase()
        self.sourceLibrary = sourceLibrary ?? SourceLibraryStore(
            repository: LocalSourceRepository(database: sessionDatabase, accessChecker: SystemSourceAccessChecker()),
            database: sessionDatabase
        )
        let configuredInferenceStore = inferenceStore ?? InferenceStore()
        self.inferenceStore = configuredInferenceStore
        let sessionRepository = sessionDatabase.map(LocalChatSessionRepository.init)
        self.memoryStore = MemoryStore(repository: sessionDatabase.map(LocalMemoryRepository.init) ?? UnavailableMemoryRepository())
        let responseCache: any ResponseCaching = sessionDatabase.map(LocalResponseCache.init) ?? InMemoryResponseCache()
        self.chatStore = ChatStore(
            responder: AnswerPipeline.responder(
                provider: configuredInferenceStore.provider,
                repository: self.sourceLibrary.repository,
                cache: responseCache,
                selectedModel: { configuredInferenceStore.selectedChatModel },
                selectedEmbeddingModel: { configuredInferenceStore.selectedEmbeddingModel },
                modelDigests: { await configuredInferenceStore.currentAnswerModelDigests() },
                // The selected chat model labels each question personal or
                // general in front of the rule gate.
                intentClassifier: (configuredInferenceStore.provider as? OllamaProvider)
                    .map { OllamaQuestionIntentClassifier(client: $0.client) }
            ),
            sessionRepository: sessionRepository,
            contextSafeguards: contextSafeguards,
            answerSupport: AnswerSupportStore(
                sources: self.sourceLibrary.repository,
                feedbackRepository: AnswerFeedbackRepository()
            )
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
        Task { @MainActor [sourceLibrary, inferenceStore] in
            await Task.yield()
            do {
                try await sourceLibrary.repository.bootstrap()
            } catch {
                sourceLibrary.alertMessage = "MacBrain could not prepare connected sources: \(error.localizedDescription)"
            }
            await sourceLibrary.reload()
            await chatStore.restorePersistedSessions()
            await chatStore.answerSupport.loadFeedback()
            keepContactNamesCurrent()
            await memoryStore.reload()
            await inferenceStore.refresh()
            await sourceLibrary.startAutomaticRefreshAndWait()
            // Launch has just run a pass; from here on an updated model starts one.
            inferenceStore.onEmbeddingModelUpdated = { [weak sourceLibrary] in
                sourceLibrary?.startBackgroundIndexing()
            }
        }
    }

    /// Reads contact names again when a Contacts source was synced, added or
    /// removed, or its access changed; not on every other source's progress.
    private func keepContactNamesCurrent() {
        contactNameUpdates = sourceLibrary.$records
            .map { records in
                records.filter { $0.kind == .contacts }
                    .map { "\($0.id) \($0.status) \($0.lastSuccessfulSync?.timeIntervalSince1970 ?? 0)" }
            }
            .removeDuplicates()
            .sink { [answerSupport = chatStore.answerSupport] _ in
                Task { await answerSupport.refreshNames() }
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
