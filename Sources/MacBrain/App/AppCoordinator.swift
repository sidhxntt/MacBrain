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
    let settings: AppSettingsStore
    let readiness: ReadinessStore
    let storageStore: StorageStore
    let shortcutController = GlobalShortcutController()
    private let powerMonitor = PowerMonitor()
    private let wakeKeeper = WakeKeeper()
    private var contactNameUpdates: AnyCancellable?
    private var settingsUpdates = Set<AnyCancellable>()
    /// The last change to syncing; the next one waits for it.
    private var syncSettingsTask: Task<Void, Never>?

    init(
        sourceLibrary: SourceLibraryStore? = nil,
        inferenceStore: InferenceStore? = nil,
        onboardingStore: OnboardingStore? = nil,
        settings: AppSettingsStore? = nil,
        readinessDefaults: UserDefaults = .standard
    ) {
        self.settings = settings ?? AppSettingsStore()
        self.onboardingStore = onboardingStore ?? OnboardingStore()
        let sessionDatabase = try? MacBrainDatabase()
        storageStore = StorageStore(database: sessionDatabase)
        self.sourceLibrary = sourceLibrary ?? SourceLibraryStore(
            repository: LocalSourceRepository(database: sessionDatabase, accessChecker: SystemSourceAccessChecker()),
            database: sessionDatabase
        )
        let configuredInferenceStore = inferenceStore ?? InferenceStore()
        self.inferenceStore = configuredInferenceStore
        let sessionRepository = sessionDatabase.map(LocalChatSessionRepository.init)
        self.memoryStore = MemoryStore(repository: sessionDatabase.map(LocalMemoryRepository.init) ?? UnavailableMemoryRepository())
        let responseCache: any ResponseCaching = sessionDatabase.map(LocalResponseCache.init) ?? InMemoryResponseCache()
        let readiness = ReadinessStore(
            inferenceStore: configuredInferenceStore, sourceLibrary: self.sourceLibrary,
            onboardingStore: self.onboardingStore, defaults: readinessDefaults
        )
        self.readiness = readiness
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
            waitsForSavedSessions: true,
            canAnswer: {
                readiness.update()
                return readiness.canAnswer
            },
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
            selectedEmbeddingModel: { [inferenceStore] in inferenceStore.selectedEmbeddingModel },
            isEmbeddingModelMissing: { [inferenceStore] in inferenceStore.brain == .missing }
        )
        // Also while launch is still at work: setup's download may end then.
        inferenceStore.onEmbeddingModelUpdated = { [weak sourceLibrary] in
            sourceLibrary?.startBackgroundIndexing()
        }
        applySettings()
        Task { @MainActor [sourceLibrary, inferenceStore] in
            await Task.yield()
            do {
                try await sourceLibrary.repository.bootstrap()
            } catch {
                sourceLibrary.alertMessage = "MacBrain could not prepare connected sources: \(error.localizedDescription)"
            }
            await sourceLibrary.reload()
            await chatStore.restorePersistedSessions()
            deleteOldChats()
            await chatStore.answerSupport.loadFeedback()
            keepContactNamesCurrent()
            await memoryStore.reload()
            await inferenceStore.refresh()
            await syncSettingsTask?.value
            await sourceLibrary.startAutomaticRefreshAndWait()
        }
    }

    private func applySettings() {
        shortcutController.onPress = { [weak self] in self?.toggleMainWindow() }
        settings.$shortcut
            .sink { [shortcutController] in shortcutController.register($0) }
            .store(in: &settingsUpdates)
        settings.$syncFrequency
            .combineLatest(settings.$pausesOnBattery, powerMonitor.$isOnBattery)
            .sink { [weak self] frequency, pausesOnBattery, isOnBattery in
                self?.setSync(every: frequency.interval, isPaused: pausesOnBattery && isOnBattery)
            }
            .store(in: &settingsUpdates)
        // Back from System Settings, where access may have been allowed.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [sourceLibrary] _ in
                Task { @MainActor in
                    guard sourceLibrary.records.contains(where: { $0.status == .needsAuthorization }) else { return }
                    await sourceLibrary.retryAuthorizationNeededSources()
                }
            }
            .store(in: &settingsUpdates)
        inferenceStore.$setupProgress
            .combineLatest(readiness.$lock, sourceLibrary.$isAutomaticWorkPaused)
            .sink { [wakeKeeper] progress, lock, isPaused in
                if let progress {
                    wakeKeeper.update(.downloading(progress))
                } else if case .learning(let fraction) = lock, !isPaused {
                    wakeKeeper.update(.reading(fraction))
                } else {
                    wakeKeeper.update(nil)
                }
            }
            .store(in: &settingsUpdates)
        // With the lid closed the Mac sleeps all the same, and the download breaks off.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [inferenceStore] _ in
                Task { @MainActor in inferenceStore.retrySetupDownloadSoon(after: .seconds(5)) }
            }
            .store(in: &settingsUpdates)
        // For an app that stays open; launch deletes what is due by then.
        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.deleteOldChats() }
            }
            .store(in: &settingsUpdates)
    }

    private func setSync(every interval: Duration?, isPaused: Bool) {
        let previous = syncSettingsTask
        syncSettingsTask = Task { [sourceLibrary] in
            await previous?.value
            await sourceLibrary.setAutomaticSync(every: interval, isPaused: isPaused)
        }
    }

    func deleteOldChats() {
        guard let cutoff = settings.chatRetention.cutoff() else { return }
        chatStore.deleteChats(lastUsedBefore: cutoff)
    }

    /// Hides MacBrain when it is in front. Otherwise opening the app again, as
    /// a click in the Dock does, also brings back a closed or minimised window.
    private func toggleMainWindow() {
        if NSApp.isActive, NSApp.keyWindow != nil {
            NSApp.hide(nil)
        } else {
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: .init())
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
        logger.info("Application stopped")
    }
}
