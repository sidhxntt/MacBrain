import Foundation

enum InferenceRole: String, Codable, Sendable, Equatable {
    case system
    case user
    case assistant
}

struct InferenceChatMessage: Codable, Sendable, Equatable {
    let role: InferenceRole
    let content: String

    static func system(_ content: String) -> Self { .init(role: .system, content: content) }
    static func user(_ content: String) -> Self { .init(role: .user, content: content) }
    static func assistant(_ content: String) -> Self { .init(role: .assistant, content: content) }
}

struct InferenceModel: Codable, Sendable, Equatable, Identifiable {
    let name: String
    let size: Int64?
    let parameterSize: String?
    let quantization: String?
    /// Identifies the installed weights and settings behind `name`.
    var digest: String? = nil

    var id: String { name }
}

struct InferenceEmbedding: Sendable, Equatable {
    let values: [Float]
}

struct OllamaPullProgress: Sendable, Equatable {
    let status: String
    let completed: Int64?
    let total: Int64?

    var fractionCompleted: Double? {
        guard let completed, let total, total > 0 else { return nil }
        return min(1, Double(completed) / Double(total))
    }
}

enum InferenceProviderStatus: Sendable, Equatable {
    case checking
    case runtimeMissing
    case unavailable(String)
    case ready(models: [InferenceModel])
}

/// How a chat answer ended, as the model reports it.
struct ChatCompletion: Sendable, Equatable {
    /// Ollama's `done_reason`: "stop", or "length" when the answer hit
    /// `num_predict` or the end of the context window. `nil` when unknown.
    let doneReason: String?
    let promptTokens: Int?
    let answerTokens: Int?
    /// How long the runtime spent loading the model for this answer. A few
    /// tens of milliseconds when it was already in memory; seconds when it
    /// was not. `nil` when unknown.
    var loadMilliseconds: Int? = nil

    static let unknown = ChatCompletion(doneReason: nil, promptTokens: nil, answerTokens: nil)

    /// The answer stopped before the model finished it.
    var wasCut: Bool { doneReason == "length" }

    /// The answer stopped because prompt and answer filled `contextWindow`,
    /// not because it reached its own length limit. True when the counts
    /// are unknown: the prompt is then the only thing that can be smaller.
    func filledWindow(_ contextWindow: Int) -> Bool {
        guard wasCut else { return false }
        guard let promptTokens, let answerTokens else { return true }
        return promptTokens + answerTokens >= contextWindow
    }
}

/// One element of a chat answer: a piece of its text, or how it ended.
enum ChatStreamEvent: Sendable, Equatable {
    case token(String)
    case finished(ChatCompletion)
}

protocol InferenceProvider: Sendable {
    func status() async -> InferenceProviderStatus
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error>
    /// The answer's text with how it ended. Providers that cannot tell end
    /// with `ChatCompletion.unknown`.
    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error>
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding]
    /// One embed request with no retry inside the provider. For callers that
    /// run their own retry policy (the indexing jobs).
    func embeddingsOnce(model: String, input: [String]) async throws -> [InferenceEmbedding]
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error>
    func unload(model: String) async
    /// The installed models' digests as they are now, or `nil` when the
    /// provider cannot say (it is not running, or has none).
    func modelDigests() async -> ModelDigests?
}

extension InferenceProvider {
    /// Providers that cannot explicitly unload retain their existing lifecycle behavior.
    func unload(model: String) async {}

    func modelDigests() async -> ModelDigests? { nil }

    /// Providers that do not retry internally need no separate path.
    func embeddingsOnce(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        try await embeddings(model: model, input: input)
    }

    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let tokens = streamChat(model: model, messages: messages)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await token in tokens { continuation.yield(.token(token)) }
                    continuation.yield(.finished(.unknown))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
