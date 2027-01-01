import Foundation

/// The digests of the installed local models, by model name.
///
/// A model name is a label that can move: `ollama pull qwen3:8b` may put other
/// weights behind the same name. The digest Ollama reports identifies what
/// is really installed, so it decides whether a stored answer or a stored
/// vector still belongs to the model in use.
struct ModelDigests: Sendable, Equatable {
    private let byName: [String: String]

    init(_ models: [InferenceModel]) {
        byName = Dictionary(
            models.compactMap { model in
                model.digest.map { (EmbeddingModelConfiguration.canonicalName(of: model.name), $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// `nil` when the model is not installed or its digest is not known.
    subscript(model: String) -> String? {
        byName[EmbeddingModelConfiguration.canonicalName(of: model)]
    }
}

/// The digests of the two models an answer comes from. `nil` for a model
/// whose digest was never seen.
struct AnswerModelDigests: Sendable, Equatable {
    var chat: String?
    var embedding: String?

    static let unknown = AnswerModelDigests()
}

/// A selected model whose digest is not the one MacBrain knew.
struct ModelChange: Codable, Sendable, Equatable, Identifiable {
    enum Role: String, Codable, Sendable {
        case chat
        case embedding
    }

    let role: Role
    let model: String

    var id: String { "\(role.rawValue):\(model)" }

    var notice: String {
        switch role {
        case .chat:
            "\(model) was updated in Ollama. Answers may read differently from now on, and answers saved from the earlier version are not reused."
        case .embedding:
            "\(model) was updated in Ollama. MacBrain is rebuilding its meaning-based index in the background; until it is done, some items are found by keyword only."
        }
    }
}
