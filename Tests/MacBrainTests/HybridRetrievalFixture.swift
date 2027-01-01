import Foundation
@testable import MacBrain

/// An indexed corpus with keyword rows and vectors, answered through the
/// whole `StreamingChatResponder`, for the hybrid retrieval and relevance-gate
/// suites. Synthetic content only.
struct HybridRetrievalFixture {
    static let embeddingModel = "test-embed"

    struct Note: Sendable {
        let kind: SourceConnectorKind
        let title: String
        let text: String
        /// The vector stored for the note's chunks; `nil` embeds it with the
        /// fixture's `TopicEmbedder`, `[]` stores no vector (not yet embedded).
        var vector: [Float]?
        var metadata: [String: String]

        init(
            _ kind: SourceConnectorKind = .appleNotes,
            _ title: String,
            _ text: String,
            vector: [Float]? = nil,
            metadata: [String: String] = [:]
        ) {
            self.kind = kind
            self.title = title
            self.text = text
            self.vector = vector
            self.metadata = metadata
        }
    }

    let directory: URL
    let database: MacBrainDatabase
    let repository: LocalSourceRepository
    let provider: HybridProbeProvider
    let traces = EvalTraceBox()
    let records: [SourceConnectorKind: ConnectorRecord]
    /// The responder `ask` goes through, for suites that wrap it.
    let responder: StreamingChatResponder

    /// - Parameters:
    ///   - queryVectors: Fixed question vectors by exact question text; any
    ///     other question is embedded by `TopicEmbedder`.
    init(
        notes: [Note],
        answers: [String] = [],
        queryVectors: [String: [Float]] = [:],
        configuration: RetrievalConfiguration = .standard,
        intentClassifier: (any QuestionIntentClassifying)? = nil,
        provider: HybridProbeProvider? = nil
    ) async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-hybrid-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()

        var records = [SourceConnectorKind: ConnectorRecord]()
        let byKind = Dictionary(grouping: notes, by: \.kind)
        for (kind, kindNotes) in byKind {
            let record = ConnectorRecord(
                kind: kind,
                displayName: "Synthetic \(kind.rawValue)",
                configuration: .init(initialSyncCompleted: true),
                status: .ready,
                lastSuccessfulSync: .now
            )
            records[kind] = record
            let documents = kindNotes.map { note in
                ConnectorDocument(
                    connectorID: record.id,
                    externalID: Self.externalID(note.title),
                    title: note.title,
                    text: note.text,
                    sourceLabel: record.displayName,
                    modifiedAt: .now,
                    metadata: note.metadata
                )
            }
            _ = try await repository.commitSourceGeneration(record: record, documents: documents)

            var embeddings = [StoredEmbedding]()
            for note in kindNotes where note.vector?.isEmpty != true {
                let ids = try await database.chunkIDs(
                    sourceID: record.id,
                    documentExternalIDs: [Self.externalID(note.title)]
                )
                for chunk in try await database.chunks(ids: ids) {
                    embeddings.append(StoredEmbedding(
                        chunkID: chunk.id,
                        vector: note.vector ?? TopicEmbedder.vector(for: note.title + " " + chunk.text),
                        indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel)
                    ))
                }
            }
            _ = try await database.saveEmbeddings(embeddings)
        }
        self.records = records

        let provider = provider ?? HybridProbeProvider(answers: answers, queryVectors: queryVectors)
        let traces = traces
        self.provider = provider
        responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            selectedEmbeddingModel: { Self.embeddingModel },
            fallback: LocalMockChatResponder(),
            retrievalTimeout: .seconds(5),
            retrievalTrace: { traces.record($0) },
            intentClassifier: intentClassifier
        )
    }

    /// Asks one question and extends `history` the way `ChatStore` does.
    @discardableResult
    func ask(
        _ question: String,
        history: inout [ChatMessage],
        grounding: AnswerGroundingRecorder = AnswerGroundingRecorder()
    ) async throws -> String {
        var answer = ""
        for try await token in responder.stream(ChatRequest(
            question: question,
            conversation: history,
            grounding: grounding
        )) {
            answer.append(token)
        }
        history += [
            ChatMessage(role: .user, text: question),
            ChatMessage(role: .assistant, text: answer).groundedAsAnswer(
                citedChunkIDs: grounding.chunkIDs, usedSourceIDs: grounding.sourceIDs
            ),
        ]
        return answer
    }

    @discardableResult
    func ask(_ question: String) async throws -> String {
        var history = [ChatMessage]()
        return try await ask(question, history: &history)
    }

    /// Everything the model was sent for the last question.
    var lastPromptText: String {
        provider.lastMessages.map(\.content).joined(separator: "\n")
    }

    func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func externalID(_ title: String) -> String {
        title.lowercased().replacingOccurrences(of: " ", with: "-")
    }
}

/// Embeds text as a bag of topics: one axis per topic, set when any of the
/// topic's words occurs, plus a small constant axis so no vector is zero.
/// Two texts on the same topic score a cosine near 1 whatever their other
/// words, which is what "semantically similar" means for these tests.
enum TopicEmbedder {
    static let topics: [[String]] = [
        ["kubernetes", "container", "containers", "pods", "cluster", "docker"],
        ["travel", "flight", "visa", "japan", "tokyo", "paris", "passport", "hotel", "trip", "lisbon"],
        ["health", "vitamin", "doctor", "dentist", "cholesterol", "sleep", "vaccine", "flu", "allergy"],
        ["finance", "mortgage", "inflation", "tax", "taxes", "invoice", "budget", "stocks", "interest", "loan"],
        ["rust", "python", "swift", "programming", "compiler", "javascript", "recursion"],
        ["winter", "dark", "sunset", "daylight", "weather", "snow", "rain"],
        ["plumber", "kitchen", "sink", "bathroom", "tap", "boiler", "heating", "radiator"],
        ["aurora", "launch", "beta", "rollout"],
        ["coffee", "espresso", "recipe", "cheese", "bread", "baking"],
        ["photosynthesis", "biology", "cells", "dna", "physics", "gravity", "quantum", "atoms"],
    ]

    /// Hashed buckets for the words themselves, so two texts with no topic
    /// word are close only when they share words.
    static let wordBuckets = 16

    static func vector(for text: String) -> [Float] {
        let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        var vector = topics.map { topic -> Float in topic.contains(where: words.contains) ? 1 : 0 }
        vector.append(0.05)
        var buckets = [Float](repeating: 0, count: wordBuckets)
        for word in words where word.count > 2 {
            buckets[Int(fnv1a(word) % UInt64(wordBuckets))] += 1
        }
        let norm = buckets.reduce(0) { $0 + $1 * $1 }.squareRoot()
        // A quarter of a topic axis in all: words move a cosine a little.
        vector += buckets.map { norm > 0 ? 0.25 * $0 / norm : 0 }
        return vector
    }

    private static func fnv1a(_ text: String) -> UInt64 {
        text.utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }

    /// A unit vector at cosine `cosine` to `axis(0)` in a two-axis plane of
    /// the topic space, for fixtures that need an exact similarity.
    static func atCosine(_ cosine: Float) -> [Float] {
        var vector = [Float](repeating: 0, count: topics.count + 1 + wordBuckets)
        vector[0] = cosine
        vector[1] = (1 - cosine * cosine).squareRoot()
        return vector
    }

    /// The question vector `atCosine` is measured against.
    static var axis0: [Float] { atCosine(1) }
}

/// Answers in order (a grounded prompt gets `[S1]` appended when the queued
/// answer has no citation) and records what it was asked and embedded.
final class HybridProbeProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String]
    private let queryVectors: [String: [Float]]
    private let fixedQueryVector: [Float]?
    private let failsEmbeddings: Bool
    private var chatCalls = [[InferenceChatMessage]]()
    private var embedded = [String]()

    /// - Parameters:
    ///   - fixedQueryVector: Returned for every input when set.
    ///   - failsEmbeddings: Every embedding request fails, so meaning-based
    ///     search cannot run (an embedding model not yet available).
    init(answers: [String], queryVectors: [String: [Float]], fixedQueryVector: [Float]? = nil, failsEmbeddings: Bool = false) {
        self.answers = answers
        self.queryVectors = queryVectors
        self.fixedQueryVector = fixedQueryVector
        self.failsEmbeddings = failsEmbeddings
    }

    var lastMessages: [InferenceChatMessage] {
        lock.withLock { chatCalls.last ?? [] }
    }

    /// How many chat requests were made.
    var chatCallCount: Int {
        lock.withLock { chatCalls.count }
    }

    var lastSystemPrompt: String? {
        lastMessages.first { $0.role == .system }?.content
    }

    var embeddingInputs: [String] {
        lock.withLock { embedded }
    }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        let isGrounded = messages.first { $0.role == .system }?.content.contains("Selected local evidence") == true
        let answer = lock.withLock { () -> String in
            chatCalls.append(messages)
            let queued = answers.isEmpty ? nil : answers.removeFirst()
            if isGrounded { return queued ?? "Grounded answer. [S1]" }
            return queued ?? "A general answer."
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(answer)
            continuation.finish()
        }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        lock.withLock { embedded.append(contentsOf: input) }
        if failsEmbeddings { throw CocoaError(.featureUnsupported) }
        return input.map { text in
            InferenceEmbedding(values: fixedQueryVector ?? queryVectors[text] ?? TopicEmbedder.vector(for: text))
        }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
