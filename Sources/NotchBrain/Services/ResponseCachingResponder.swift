import CryptoKit
import Foundation

protocol SourceRevisionProviding: Sendable {
    func currentSourceRevision() async -> String
}

extension LocalSourceRepository: SourceRevisionProviding {}

protocol ResponseCaching: Sendable {
    func response(for key: ResponseCacheKey) async -> String?
    func store(_ response: String, for key: ResponseCacheKey) async
}

struct ResponseCacheKey: Sendable, Hashable {
    /// The version of everything between the question and the answer that
    /// the rest of the key does not capture: planning, retrieval, evidence
    /// selection, the prompt and model options, the answer checks.
    ///
    /// Bump it in every change to retrieval or prompting, so no answer the
    /// old pipeline wrote is ever replayed. Keys written before the version
    /// existed (it starts at 2; 1 was the unversioned key) hash material
    /// without it, so none of them can match a key built now.
    static let pipelineVersion = 2

    let value: String
    let model: String
    let sourceRevision: String

    init(
        prompt: String,
        conversation: [ChatMessage],
        model: String,
        sourceRevision: String,
        pipelineVersion: Int = Self.pipelineVersion
    ) {
        self.model = model
        self.sourceRevision = sourceRevision
        let history = conversation.suffix(8).map { message in
            let grounding = message.groundingSourceIDs.sorted().joined(separator: ",")
            // A follow-up retrieves the chunks the previous answer cited.
            let chunks = message.groundingChunkIDs.map(\.uuidString).joined(separator: ",")
            return "\(message.role.rawValue):\(Self.normalize(message.text)):grounding=\(grounding):chunks=\(chunks)"
        }.joined(separator: "\n")
        let material = [
            "pipeline=\(pipelineVersion)", model, sourceRevision, history, Self.normalize(prompt)
        ].joined(separator: "\n---\n")
        value = Self.digest(material)
    }

    private static func normalize(_ input: String) -> String {
        input
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func digest(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

actor InMemoryResponseCache: ResponseCaching {
    private var responses: [ResponseCacheKey: String] = [:]

    func response(for key: ResponseCacheKey) -> String? { responses[key] }

    func store(_ response: String, for key: ResponseCacheKey) {
        responses[key] = response
    }
}

actor LocalResponseCache: ResponseCaching {
    private let database: NotchBrainDatabase

    init(database: NotchBrainDatabase) {
        self.database = database
    }

    func response(for key: ResponseCacheKey) async -> String? {
        try? await database.cachedResponse(for: key.value)
    }

    func store(_ response: String, for key: ResponseCacheKey) async {
        try? await database.saveCachedResponse(
            response,
            key: key.value,
            model: key.model,
            sourceRevision: key.sourceRevision
        )
    }
}

struct ResponseCachingResponder: ChatResponder {
    let upstream: any ChatResponder
    let cache: any ResponseCaching
    let sourceRevisionProvider: any SourceRevisionProviding
    let selectedModel: @MainActor @Sendable () -> String
    let queryPlanner: LocalQueryPlanner

    init(
        upstream: any ChatResponder,
        cache: any ResponseCaching,
        sourceRevisionProvider: any SourceRevisionProviding,
        selectedModel: @escaping @MainActor @Sendable () -> String,
        queryPlanner: LocalQueryPlanner = LocalQueryPlanner()
    ) {
        self.upstream = upstream
        self.cache = cache
        self.sourceRevisionProvider = sourceRevisionProvider
        self.selectedModel = selectedModel
        self.queryPlanner = queryPlanner
    }

    func respond(to prompt: String) async throws -> String {
        var response = ""
        for try await token in stream(to: prompt) { response.append(token) }
        return response
    }

    func stream(to prompt: String) -> AsyncThrowingStream<String, Error> {
        stream(to: prompt, conversation: [])
    }

    func stream(to prompt: String, conversation: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        stream(ChatRequest(question: prompt, conversation: conversation))
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                // Policy, routing and cacheability look at the question only.
                let prompt = request.question
                let conversation = request.conversation
                if let privacyResponse = PrivacyPromptPolicy.response(for: prompt) {
                    continuation.yield(privacyResponse)
                    continuation.finish()
                    return
                }

                let plan = queryPlanner.plan(
                    prompt: prompt,
                    records: [],
                    conversation: conversation
                )
                // The same follow-up test retrieval uses: a follow-up is
                // searched with earlier questions and carries chunks over.
                let isFollowUp = queryPlanner.followUp(prompt: prompt, conversation: conversation) != nil
                guard ResponseCachePolicy.mayUseCache(
                    question: prompt,
                    attachedContext: request.attachedContext,
                    plan: plan,
                    isFollowUp: isFollowUp
                ) else {
                    await Self.forward(upstream.stream(request), to: continuation)
                    return
                }

                let model = await selectedModel()
                let revision = await sourceRevisionProvider.currentSourceRevision()
                let key = ResponseCacheKey(
                    prompt: prompt,
                    conversation: conversation,
                    model: model,
                    sourceRevision: revision
                )

                // A stored answer the current rules would refuse is not
                // replayed either.
                if let cached = await cache.response(for: key), ResponseCachePolicy.mayStore(cached) {
                    continuation.yield(cached)
                    continuation.finish()
                    return
                }

                var response = ""
                do {
                    for try await token in upstream.stream(request) {
                        try Task.checkCancellation()
                        response.append(token)
                        continuation.yield(token)
                    }
                    if ResponseCachePolicy.mayStore(response) {
                        await cache.store(response, for: key)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: OllamaClientError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func forward(
        _ stream: AsyncThrowingStream<String, Error>,
        to continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async {
        do {
            for try await token in stream {
                try Task.checkCancellation()
                continuation.yield(token)
            }
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: OllamaClientError.cancelled)
        } catch {
            continuation.finish(throwing: error)
        }
    }
}
