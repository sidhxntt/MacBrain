import Combine
import Foundation

enum LocalModelProfile: String, CaseIterable, Sendable, Identifiable {
    case balancedChat = "qwen3:8b"
    case lightweightEmbedding = "nomic-embed-text"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .balancedChat: "Qwen3 8B (recommended)"
        case .lightweightEmbedding: "Nomic Embed Text"
        }
    }

    var estimatedDiskGB: Double {
        switch self {
        case .balancedChat: 5.2
        case .lightweightEmbedding: 0.3
        }
    }

    var estimatedMemoryGB: Double {
        switch self {
        case .balancedChat: 8
        case .lightweightEmbedding: 1
        }
    }
}

/// Whether the two models answers need are here, as last seen.
enum BrainState: Equatable, Sendable {
    case unknown, noOllama, notResponding, missing, ready
}

@MainActor
final class InferenceStore: ObservableObject {
    /// Unlike `status` this keeps its value while Ollama is asked again, so
    /// what it locks does not blink.
    @Published private(set) var brain: BrainState = .unknown
    @Published private(set) var status: InferenceProviderStatus = .checking
    @Published private(set) var availableModels: [InferenceModel] = []
    @Published private(set) var lastError: String?
    /// How much of the models setup asked for is here, from 0 to 1, while
    /// they are being downloaded.
    @Published private(set) var setupProgress: Double?
    @Published private(set) var setupDownloadFailed = false
    /// The one of them that is downloaded now, and how much of it is here.
    @Published private(set) var downloadingModel: LocalModelProfile?
    @Published private(set) var downloadingModelProgress = 0.0
    /// Selected models that were updated behind their name and that the user
    /// has not dismissed yet. Kept across launches.
    @Published private(set) var modelChanges: [ModelChange]
    @Published var selectedChatModel: String {
        didSet { preferences.set(selectedChatModel, forKey: Keys.chatModel) }
    }
    @Published var selectedEmbeddingModel: String {
        didSet { preferences.set(selectedEmbeddingModel, forKey: Keys.embeddingModel) }
    }

    /// Called when the selected embedding model's digest changed: the stored
    /// vectors are of the earlier version until the next indexing pass, so
    /// one should start now.
    var onEmbeddingModelUpdated: (() -> Void)?

    let provider: any InferenceProvider
    private let preferences: UserDefaults
    private var downloadTask: Task<Void, Never>?
    private var downloadRetryTask: Task<Void, Never>?
    /// Shorter in tests.
    var downloadRetryDelay: Duration = .seconds(30)

    init(provider: any InferenceProvider = OllamaProvider(), preferences: UserDefaults = .standard) {
        self.provider = provider
        self.preferences = preferences
        self.selectedChatModel = Self.savedLocalModel(preferences, Keys.chatModel) ?? LocalModelProfile.balancedChat.rawValue
        self.selectedEmbeddingModel = Self.savedLocalModel(preferences, Keys.embeddingModel) ?? LocalModelProfile.lightweightEmbedding.rawValue
        self.modelChanges = preferences.data(forKey: Keys.modelChanges)
            .flatMap { try? JSONDecoder().decode([ModelChange].self, from: $0) } ?? []
    }

    var requiredModels: [LocalModelProfile] { [.balancedChat, .lightweightEmbedding] }

    var availableChatModels: [InferenceModel] {
        availableModels.filter { !Self.isEmbeddingModel($0) }
    }

    var availableEmbeddingModels: [InferenceModel] {
        availableModels.filter(Self.isEmbeddingModel)
    }

    var isReadyForLocalChat: Bool {
        guard case let .ready(models) = status else { return false }
        let names = Set(models.map(\.name))
        return names.contains(selectedChatModel) && names.contains(selectedEmbeddingModel)
    }

    var isBrainReady: Bool { brain == .ready }

    var missingRequiredModels: [LocalModelProfile] {
        let names = Set(availableModels.map(\.name))
        return requiredModels.filter { !names.contains($0.rawValue) }
    }

    /// Conservative warning: model files above 12 GB can leave too little headroom on the MVP 24 GB target.
    var selectedModelMemoryWarning: String? {
        guard let model = availableModels.first(where: { $0.name == selectedChatModel }),
              let size = model.size,
              size > 12_000_000_000
        else { return nil }
        return "This model may exceed safe unified-memory headroom. Close other apps or choose a smaller local model before generating."
    }

    func refresh() async {
        status = .checking
        let newStatus = await provider.status()
        status = newStatus
        if case let .ready(models) = newStatus {
            availableModels = models
            normalizeModelSelections()
            noteDigests(ModelDigests(models))
            lastError = nil
        } else {
            availableModels = []
        }
        brain = switch newStatus {
        case .checking: brain
        case .runtimeMissing: .noOllama
        case .unavailable: .notResponding
        case .ready: isReadyForLocalChat ? .ready : .missing
        }
        // macOS restarts MacBrain when Full Disk Access is allowed. Ollama
        // keeps what it has, so the download goes on from there.
        if brain == .missing, !setupDownloadFailed, preferences.bool(forKey: Keys.isDownloading) {
            downloadRequiredModels()
        }
    }

    /// Downloads every required model that is missing, one after the other.
    func downloadRequiredModels() {
        let missing = missingRequiredModels
        guard downloadTask == nil, !missing.isEmpty else { return }
        lastError = nil
        setupDownloadFailed = false
        setupProgress = 0
        preferences.set(true, forKey: Keys.isDownloading)
        downloadTask = Task { [weak self] in
            await self?.download(missing)
            // Cancelled, another download may have begun since.
            guard !Task.isCancelled else { return }
            self?.endSetupDownload()
        }
    }

    private func download(_ models: [LocalModelProfile]) async {
        let total = models.reduce(0) { $0 + $1.estimatedDiskGB }
        var finished = 0.0
        do {
            for model in models {
                downloadingModel = model
                downloadingModelProgress = 0
                for try await progress in provider.pull(model: model.rawValue) {
                    try Task.checkCancellation()
                    // Ollama counts each file of a model from zero. Nearly all
                    // of it is one file, and the bar must not go backwards.
                    let gigabytes = min(Double(progress.completed ?? 0) / 1_000_000_000, model.estimatedDiskGB)
                    downloadingModelProgress = max(downloadingModelProgress, gigabytes / model.estimatedDiskGB)
                    setupProgress = (finished + downloadingModelProgress * model.estimatedDiskGB) / total
                }
                finished += model.estimatedDiskGB
                // Also when another model was here before: MacBrain is tuned
                // to these two.
                switch model {
                case .balancedChat: selectedChatModel = model.rawValue
                case .lightweightEmbedding: selectedEmbeddingModel = model.rawValue
                }
                await refresh()
            }
            preferences.set(false, forKey: Keys.isDownloading)
            // What was synced meanwhile has waited for the embedding model.
            onEmbeddingModelUpdated?()
        } catch is CancellationError {
        } catch {
            setupDownloadFailed = true
            lastError = error.localizedDescription
            retrySetupDownloadSoon(after: downloadRetryDelay)
        }
    }

    func cancelDownload() {
        downloadRetryTask?.cancel()
        preferences.set(false, forKey: Keys.isDownloading)
        downloadTask?.cancel()
        endSetupDownload()
    }

    /// Tries a download that broke off again by itself, for as long as it takes:
    /// after sleep or a lost connection nobody may be there to press a button.
    /// Ollama keeps what it has.
    func retrySetupDownloadSoon(after delay: Duration) {
        guard setupDownloadFailed, preferences.bool(forKey: Keys.isDownloading) else { return }
        downloadRetryTask?.cancel()
        downloadRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.setupDownloadFailed else { return }
            self.downloadRequiredModels()
        }
    }

    private func endSetupDownload() {
        downloadTask = nil
        setupProgress = nil
        downloadingModel = nil
    }

    func unloadIdleChatModel() async {
        await provider.unload(model: selectedChatModel)
    }

    // MARK: Model digests

    /// The digests of the selected models, asked from the provider now, so a
    /// model updated while MacBrain runs is noticed at the next question.
    /// The last known ones when the provider does not say.
    func currentAnswerModelDigests() async -> AnswerModelDigests {
        if let digests = await provider.modelDigests() { noteDigests(digests) }
        let known = knownDigests
        return AnswerModelDigests(
            chat: known[EmbeddingModelConfiguration.canonicalName(of: selectedChatModel)],
            embedding: known[EmbeddingModelConfiguration.canonicalName(of: selectedEmbeddingModel)]
        )
    }

    func dismissModelChanges() {
        modelChanges = []
        preferences.removeObject(forKey: Keys.modelChanges)
    }

    /// Records the selected models' digests. The first digest seen for a model
    /// (a new install, or the first launch of a version that records them)
    /// is only recorded; a different one later is a change.
    private func noteDigests(_ digests: ModelDigests) {
        var known = knownDigests
        var changes = modelChanges
        var embeddingModelWasUpdated = false
        for (role, model) in [(ModelChange.Role.chat, selectedChatModel), (.embedding, selectedEmbeddingModel)] {
            guard let digest = digests[model] else { continue }
            let name = EmbeddingModelConfiguration.canonicalName(of: model)
            if let previous = known[name], previous != digest {
                let change = ModelChange(role: role, model: model)
                if !changes.contains(change) { changes.append(change) }
                if role == .embedding { embeddingModelWasUpdated = true }
            }
            known[name] = digest
        }
        if known != knownDigests { preferences.set(known, forKey: Keys.modelDigests) }
        if changes != modelChanges {
            modelChanges = changes
            preferences.set(try? JSONEncoder().encode(changes), forKey: Keys.modelChanges)
        }
        if embeddingModelWasUpdated { onEmbeddingModelUpdated?() }
    }

    /// Model name to the digest last seen for it.
    private var knownDigests: [String: String] {
        preferences.dictionary(forKey: Keys.modelDigests) as? [String: String] ?? [:]
    }

    private enum Keys {
        static let modelDigests = "MacBrain.Ollama.modelDigests"
        static let modelChanges = "MacBrain.Ollama.modelChanges"
        static let isDownloading = "MacBrain.Ollama.isDownloadingRequiredModels"
        static let chatModel = "MacBrain.Ollama.selectedChatModel"
        static let embeddingModel = "MacBrain.Ollama.selectedEmbeddingModel"
    }

    /// The model chosen in an earlier run, unless it is one of Ollama's online
    /// models, which earlier versions offered.
    private static func savedLocalModel(_ preferences: UserDefaults, _ key: String) -> String? {
        preferences.string(forKey: key).flatMap { OllamaClient.isCloudModel($0) ? nil : $0 }
    }

    /// Without any usable model the recommended one is selected, so that a
    /// model Ollama no longer lists as local is not asked again.
    private func normalizeModelSelections() {
        let chatModels = availableChatModels
        let embeddingModels = availableEmbeddingModels

        if !chatModels.contains(where: { $0.name == selectedChatModel }) {
            let recommended = LocalModelProfile.balancedChat.rawValue
            selectedChatModel = preferredModel(in: chatModels, named: recommended)?.name ?? recommended
        }

        if !embeddingModels.contains(where: { $0.name == selectedEmbeddingModel }) {
            let recommended = LocalModelProfile.lightweightEmbedding.rawValue
            selectedEmbeddingModel = preferredModel(in: embeddingModels, named: recommended)?.name ?? recommended
        }
    }

    private func preferredModel(in models: [InferenceModel], named preferredName: String) -> InferenceModel? {
        models.first(where: { $0.name == preferredName }) ?? models.first
    }

    private static func isEmbeddingModel(_ model: InferenceModel) -> Bool {
        let name = model.name.lowercased()
        return ["embed", "embedding", "nomic", "bge", "gte", "e5", "mxbai", "snowflake", "minilm"].contains {
            name.contains($0)
        }
    }
}
