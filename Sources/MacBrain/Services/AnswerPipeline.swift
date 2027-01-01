import Foundation

/// Builds the responder the chat asks: the response cache in front of
/// planning, retrieval, the intent check and the model.
///
/// `AppCoordinator` and the conversation eval both build it here, so what
/// the eval measures is what the app runs.
enum AnswerPipeline {
    /// - Parameters:
    ///   - modelDigests: What is installed behind the two model names; part
    ///     of the cache key.
    ///   - intentClassifier: Labels each question personal or general in
    ///     front of the rule gate.
    ///   - retrievalTrace: `nil` in the app.
    static func responder(
        provider: any InferenceProvider,
        repository: LocalSourceRepository,
        cache: any ResponseCaching,
        selectedModel: @escaping @MainActor @Sendable () -> String,
        selectedEmbeddingModel: @escaping @MainActor @Sendable () -> String,
        modelDigests: @escaping @MainActor @Sendable () async -> AnswerModelDigests = { .unknown },
        intentClassifier: (any QuestionIntentClassifying)?,
        retrievalTrace: RetrievalTraceSink? = nil
    ) -> ResponseCachingResponder {
        ResponseCachingResponder(
            upstream: StreamingChatResponder(
                provider: provider,
                repository: repository,
                selectedModel: selectedModel,
                selectedEmbeddingModel: selectedEmbeddingModel,
                fallback: LocalKnowledgeResponder(repository: repository),
                queryPlanner: LocalQueryPlanner(),
                connectorQueryService: ConnectorQueryService(repository: repository),
                retrievalTrace: retrievalTrace,
                intentClassifier: intentClassifier
            ),
            cache: cache,
            sourceRevisionProvider: repository,
            selectedModel: selectedModel,
            selectedEmbeddingModel: selectedEmbeddingModel,
            modelDigests: modelDigests
        )
    }
}
