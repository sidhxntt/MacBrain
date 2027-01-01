import Foundation
import XCTest
@testable import MacBrain

@MainActor
final class InferenceStoreTests: XCTestCase {
    func testRefreshShowsRuntimeMissingState() async {
        let store = InferenceStore(provider: TestInferenceProvider(statusValue: .runtimeMissing), preferences: transientPreferences())

        await store.refresh()

        XCTAssertEqual(store.status, .runtimeMissing)
        XCTAssertTrue(store.availableModels.isEmpty)
    }

    func testRefreshMarksRequiredModelsReadyWhenInstalled() async {
        let models = [
            InferenceModel(name: "qwen3:8b", size: 5_000_000_000, parameterSize: "8B", quantization: "Q4_K_M"),
            InferenceModel(name: "nomic-embed-text", size: 274_000_000, parameterSize: nil, quantization: nil)
        ]
        let store = InferenceStore(provider: TestInferenceProvider(statusValue: .ready(models: models)), preferences: transientPreferences())

        await store.refresh()

        XCTAssertTrue(store.isReadyForLocalChat)
        XCTAssertEqual(store.selectedChatModel, "qwen3:8b")
        XCTAssertEqual(store.selectedEmbeddingModel, "nomic-embed-text")
    }

    func testRefreshReplacesChatModelSavedAsEmbeddingModel() async {
        let models = [
            InferenceModel(name: "qwen3:8b", size: 5_000_000_000, parameterSize: "8B", quantization: "Q4_K_M"),
            InferenceModel(name: "nomic-embed-text", size: 274_000_000, parameterSize: nil, quantization: nil)
        ]
        let preferences = transientPreferences()
        preferences.set("qwen3:8b", forKey: "MacBrain.Ollama.selectedEmbeddingModel")
        let store = InferenceStore(provider: TestInferenceProvider(statusValue: .ready(models: models)), preferences: preferences)

        await store.refresh()

        XCTAssertEqual(store.selectedEmbeddingModel, "nomic-embed-text")
    }

    func testASavedOnlineModelIsReplacedBeforeAnythingIsAsked() {
        let preferences = transientPreferences()
        preferences.set("gpt-oss:120b-cloud", forKey: "MacBrain.Ollama.selectedChatModel")

        let store = InferenceStore(provider: TestInferenceProvider(statusValue: .ready(models: [])), preferences: preferences)

        XCTAssertEqual(store.selectedChatModel, "qwen3:8b")
    }

    func testASavedModelThatIsNotLocalIsDroppedWhenNoOtherIsInstalled() async {
        let preferences = transientPreferences()
        preferences.set("my-alias", forKey: "MacBrain.Ollama.selectedChatModel")
        let store = InferenceStore(provider: TestInferenceProvider(statusValue: .ready(models: [])), preferences: preferences)

        await store.refresh()

        XCTAssertEqual(store.selectedChatModel, "qwen3:8b")
    }

    private func transientPreferences() -> UserDefaults {
        let suite = "InferenceStoreTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        return preferences
    }
}

private struct TestInferenceProvider: InferenceProvider {
    let statusValue: InferenceProviderStatus
    let pullEvents: [OllamaPullProgress]

    init(
        statusValue: InferenceProviderStatus,
        pullEvents: [OllamaPullProgress] = []
    ) {
        self.statusValue = statusValue
        self.pullEvents = pullEvents
    }

    func status() async -> InferenceProviderStatus {
        return statusValue
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { [] }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { continuation in
            for event in pullEvents { continuation.yield(event) }
            continuation.finish()
        }
    }
}
