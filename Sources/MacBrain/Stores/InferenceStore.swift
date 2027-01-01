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

@MainActor
final class InferenceStore: ObservableObject {
    @Published private(set) var status: InferenceProviderStatus = .checking
    @Published private(set) var availableModels: [InferenceModel] = []
    @Published private(set) var download: OllamaPullProgress?
    @Published private(set) var lastError: String?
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

    init(provider: any InferenceProvider = OllamaProvider(), preferences: UserDefaults = .standard) {
        self.provider = provider
        self.preferences = preferences
        self.selectedChatModel = preferences.string(forKey: Keys.chatModel) ?? LocalModelProfile.balancedChat.rawValue
        self.selectedEmbeddingModel = preferences.string(forKey: Keys.embeddingModel) ?? LocalModelProfile.lightweightEmbedding.rawValue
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
    }

    func download(model: String) async {
        lastError = nil
        do {
            for try await progress in provider.pull(model: model) {
                try Task.checkCancellation()
                download = progress
            }
            download = nil
            await refresh()
        } catch is CancellationError {
            download = nil
        } catch {
            download = nil
            lastError = error.localizedDescription
        }
    }

    func startDownload(model: String) {
        guard downloadTask == nil else { return }
        downloadTask = Task { [weak self] in
            guard let self else { return }
            await self.download(model: model)
            self.downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        download = nil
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
        static let chatModel = "MacBrain.Ollama.selectedChatModel"
        static let embeddingModel = "MacBrain.Ollama.selectedEmbeddingModel"
    }

    private func normalizeModelSelections() {
        let chatModels = availableChatModels
        let embeddingModels = availableEmbeddingModels

        if !chatModels.contains(where: { $0.name == selectedChatModel }),
           let replacement = preferredModel(in: chatModels, named: LocalModelProfile.balancedChat.rawValue) {
            selectedChatModel = replacement.name
        }

        if !embeddingModels.contains(where: { $0.name == selectedEmbeddingModel }),
           let replacement = preferredModel(in: embeddingModels, named: LocalModelProfile.lightweightEmbedding.rawValue) {
            selectedEmbeddingModel = replacement.name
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
