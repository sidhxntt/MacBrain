import Accelerate
import Foundation

/// The one place that defines which stored vectors are current.
///
/// Every vector is written with `currentIdentifier(embeddingModel:)`, and the
/// backfill, the coverage counts and vector search treat a vector stored under
/// any other identifier as missing. The identifier names everything that
/// decides what a stored vector means: the model, the task-prefix scheme, how
/// many of the model's dimensions are kept, the header embedded with each
/// chunk, and the storage format. Changing any of
/// them therefore re-embeds the whole index automatically, and a query vector
/// is never compared with vectors produced under another scheme.
enum EmbeddingIndex {
    /// `app_metadata` key under which the indexing pass records the identifier
    /// it is writing, so `scripts/index-diagnostics.sh` reports coverage for
    /// the same identifier the app uses.
    static let metadataKey = "embedding_index_identifier"

    /// `app_metadata` key under which the indexing pass records the output
    /// size it last received from a model whose output did not have the size
    /// its configuration expects (`<model>|<dimension>`), so a relaunch writes
    /// under the same identifier without first wasting a batch.
    static let outputDimensionMetadataKey = "embedding_output_dimension"

    /// `app_metadata` key prefix, followed by the model's canonical name:
    /// the digest of the installed model whose vectors the index holds. It
    /// is kept beside the vectors, not in the preferences, so a restored
    /// database is checked against the model it was really built with.
    static let modelDigestMetadataPrefix = "embedding_model_digest:"

    /// Whether `identifier` names vectors made by `embeddingModel`, in any
    /// scheme or size.
    static func identifier(_ identifier: String, isFor embeddingModel: String) -> Bool {
        identifier.hasPrefix(EmbeddingModelConfiguration.resolve(embeddingModel).model + "|")
    }

    /// The identifier for the output size the configuration expects.
    static func currentIdentifier(embeddingModel: String) -> String {
        identifier(embeddingModel: embeddingModel, outputDimension: nil)
    }

    /// The identifier for vectors made from outputs of `outputDimension`
    /// components (`nil`: the size the configuration expects). A model that
    /// is configured to be truncated but returns another size is not the
    /// model the configuration describes, so its vectors are stored whole
    /// under `dim:native-<size>` and every vector stored under the expected
    /// size counts as stale.
    static func identifier(embeddingModel: String, outputDimension: Int?) -> String {
        let configuration = EmbeddingModelConfiguration.resolve(embeddingModel)
        return [
            configuration.model,
            "prefix:\(configuration.prefixes.scheme)",
            "dim:\(configuration.dimensionScheme(outputDimension: outputDimension))",
            "header:\(EmbeddingInput.headerScheme)",
            "format:\(EmbeddingVectorCodec.formatVersion)"
        ].joined(separator: "|")
    }
}

/// A question ready for vector search: the vector to compare and the index
/// identifier to compare it under.
///
/// The one way to build a query (Task 8 included): it adds the model's query
/// prefix, keeps the same part of the output that is stored for chunks, and
/// names the identifier those chunks are stored under, so the three can never
/// drift apart.
struct EmbeddingQuery: Equatable, Sendable {
    let vector: [Float]
    let indexIdentifier: String

    /// The text sent to the model for `question`: whitespace collapsed (the
    /// question is otherwise embedded as typed), with the query prefix.
    static func input(for question: String, embeddingModel: String) -> String {
        EmbeddingModelConfiguration.resolve(embeddingModel)
            .queryInput(question.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    /// Embeds `question` with `provider` and prepares the result.
    static func prepare(
        question: String,
        embeddingModel: String,
        using provider: any InferenceProvider
    ) async throws -> EmbeddingQuery {
        let output = try await provider.embeddings(
            model: embeddingModel,
            input: [input(for: question, embeddingModel: embeddingModel)]
        )
        return try prepared(fromQueryOutput: output.first?.values ?? [], embeddingModel: embeddingModel)
    }

    /// Prepares the model output for `input(for:embeddingModel:)`. Throws
    /// `EmbeddingQueryError.unusableOutput` for an output with no direction
    /// or a non-finite component: it would match nothing, or everything alike.
    static func prepared(fromQueryOutput output: [Float], embeddingModel: String) throws -> EmbeddingQuery {
        let configuration = EmbeddingModelConfiguration.resolve(embeddingModel)
        guard let vector = configuration.usableStoredVector(from: output) else {
            throw EmbeddingQueryError.unusableOutput
        }
        return EmbeddingQuery(
            vector: vector,
            indexIdentifier: EmbeddingIndex.identifier(embeddingModel: embeddingModel, outputDimension: output.count)
        )
    }
}

enum EmbeddingQueryError: Error, Equatable {
    case unusableOutput
}

/// The task prefixes an embedding model expects in front of its input.
struct EmbeddingTaskPrefixes: Equatable, Sendable {
    /// Names this pair of prefixes inside the index identifier. Change it
    /// whenever either prefix changes.
    let scheme: String
    let document: String
    let query: String

    static let none = EmbeddingTaskPrefixes(scheme: "none", document: "", query: "")

    /// nomic-embed-text v1 and v1.5. The model card says the input "must
    /// include a task instruction prefix": `search_document: <text>` for
    /// indexed passages and `search_query: <text>` for questions. Ollama sends
    /// the input unchanged (the model's template is `{{ .Prompt }}`), so the
    /// app has to add them.
    static let nomicSearch = EmbeddingTaskPrefixes(
        scheme: "nomic-search-v1",
        document: "search_document: ",
        query: "search_query: "
    )
}

/// How much of an embedding model's output is stored and searched.
struct EmbeddingStoredDimensions: Equatable, Sendable {
    /// Names this choice inside the index identifier.
    let scheme: String
    /// The model's full output size, when only its leading part is kept.
    let nativeCount: Int?
    let storedCount: Int?

    /// Every component the model returns.
    static let native = EmbeddingStoredDimensions(scheme: "native", nativeCount: nil, storedCount: nil)

    /// nomic-embed-text v1.5 was trained with Matryoshka Representation
    /// Learning: the leading components of its 768-dimensional output are a
    /// usable embedding on their own. Its model card gives the recipe (layer
    /// norm, keep the first N, normalise) and reports MTEB 62.28 at 768
    /// dimensions and 61.04 at 256. A third of the size means a third of the
    /// disk, memory and search time, which is what makes a source with
    /// hundreds of thousands of chunks searchable at all.
    static let nomicMatryoshka256 = EmbeddingStoredDimensions(scheme: "mrl-256-of-768", nativeCount: 768, storedCount: 256)
}

/// How text is prepared for one embedding model, and what is kept of its output.
struct EmbeddingModelConfiguration: Equatable, Sendable {
    /// The model name as the identifier records it: trimmed, lowercased and
    /// without a `:latest` tag, so `nomic-embed-text` and
    /// `nomic-embed-text:latest` share one index.
    let model: String
    let prefixes: EmbeddingTaskPrefixes
    let dimensions: EmbeddingStoredDimensions

    /// Prefixes by model family (the name before `:`). A model that is not
    /// listed gets none; add an entry here to configure one.
    static let prefixesByFamily: [String: EmbeddingTaskPrefixes] = [
        "nomic-embed-text": .nomicSearch
    ]

    /// Stored dimensions by exact model name (after `canonicalName`). Only
    /// names known to be nomic-embed-text v1.5 are listed: in the Ollama
    /// registry `latest` and `v1.5` are the same model file, while v1 of the
    /// model was not trained for truncation. Anything else keeps every
    /// component.
    static let storedDimensionsByModel: [String: EmbeddingStoredDimensions] = [
        "nomic-embed-text": .nomicMatryoshka256,
        "nomic-embed-text:v1.5": .nomicMatryoshka256,
        "nomic-embed-text:137m-v1.5-fp16": .nomicMatryoshka256
    ]

    static func resolve(_ embeddingModel: String) -> EmbeddingModelConfiguration {
        let model = canonicalName(of: embeddingModel)
        return EmbeddingModelConfiguration(
            model: model,
            prefixes: prefixesByFamily[family(of: embeddingModel)] ?? .none,
            dimensions: storedDimensionsByModel[model] ?? .native
        )
    }

    static func canonicalName(of embeddingModel: String) -> String {
        let name = embeddingModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.hasSuffix(":latest") ? String(name.dropLast(":latest".count)) : name
    }

    /// `nomic-embed-text:latest`, `nomic-embed-text:v1.5` and
    /// `library/nomic-embed-text` are all the family `nomic-embed-text`.
    static func family(of embeddingModel: String) -> String {
        let name = canonicalName(of: embeddingModel)
        let untagged = name.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        return untagged.split(separator: "/").last.map(String.init) ?? untagged
    }

    /// The text embedded for an indexed chunk: prefix, one header line, text.
    func documentInput(header: String, text: String) -> String {
        header.isEmpty ? prefixes.document + text : prefixes.document + header + "\n" + text
    }

    func documentInput(for item: EmbeddingWorkItem) -> String {
        documentInput(
            header: EmbeddingInput.header(title: item.title, date: item.date, sourceKind: item.sourceKind),
            text: item.text
        )
    }

    /// The text embedded for a question.
    func queryInput(_ query: String) -> String {
        prefixes.query + query
    }

    /// The `dim:` part of the index identifier for an output of
    /// `outputDimension` components (`nil`: the size this configuration
    /// expects).
    func dimensionScheme(outputDimension: Int?) -> String {
        guard let outputDimension, let nativeCount = dimensions.nativeCount, outputDimension != nativeCount else {
            return dimensions.scheme
        }
        return "native-\(outputDimension)"
    }

    /// `storedVector(from:)`, or `nil` when the output cannot be stored or
    /// searched: empty, with a non-finite component, or with no direction
    /// once prepared (all zeros, or a constant output of a truncated model).
    func usableStoredVector(from output: [Float]) -> [Float]? {
        guard !output.isEmpty, output.allSatisfy(\.isFinite) else { return nil }
        let stored = storedVector(from: output)
        // Relative to the output, so the rounding left when the mean of a
        // constant output is removed does not count as a direction.
        var storedSquares: Float = 0
        var outputSquares: Float = 0
        vDSP_svesq(stored, 1, &storedSquares, vDSP_Length(stored.count))
        vDSP_svesq(output, 1, &outputSquares, vDSP_Length(output.count))
        guard storedSquares.isFinite, outputSquares.isFinite, storedSquares > outputSquares * 1e-10 else { return nil }
        return stored
    }

    /// The part of a model output that is stored for a chunk and compared for
    /// a question. Both go through here, so they always have the same shape.
    ///
    /// For a truncated model this is the model card's recipe: layer norm over
    /// the full output, then the leading components. Layer norm is "subtract
    /// the mean, divide by the standard deviation"; the division scales every
    /// component alike and disappears when the result is scaled to unit
    /// length (on storage, and on every query), so only the mean is removed
    /// here. An output of an unexpected size is passed through whole.
    func storedVector(from output: [Float]) -> [Float] {
        guard let nativeCount = dimensions.nativeCount, let storedCount = dimensions.storedCount,
              output.count == nativeCount, storedCount < nativeCount else { return output }
        var mean: Float = 0
        vDSP_meanv(output, 1, &mean, vDSP_Length(nativeCount))
        var shift = -mean
        var leading = [Float](repeating: 0, count: storedCount)
        vDSP_vsadd(output, 1, &shift, &leading, 1, vDSP_Length(storedCount))
        return leading
    }
}

/// The header embedded in front of every chunk so a passage carries what it
/// is part of: title, date and kind of source, on one line, values only.
enum EmbeddingInput {
    /// Names the header layout inside the index identifier. Change it whenever
    /// `header` or `kindLabel` would produce different text.
    static let headerScheme = "title-date-kind-v1"
    static let maximumTitleLength = 120

    static func header(
        title: String,
        date: Date?,
        sourceKind: String,
        timeZone: TimeZone = .current
    ) -> String {
        let collapsedTitle = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var parts: [String] = []
        if !collapsedTitle.isEmpty {
            parts.append(String(collapsedTitle.prefix(maximumTitleLength)))
        }
        if let date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let day = calendar.dateComponents([.year, .month, .day], from: date)
            if let year = day.year, let month = day.month, let dayOfMonth = day.day {
                parts.append(String(format: "%04d-%02d-%02d", year, month, dayOfMonth))
            }
        }
        let kind = kindLabel(for: sourceKind)
        if !kind.isEmpty {
            parts.append(kind)
        }
        return parts.joined(separator: " | ")
    }

    /// A plain noun for each connector kind (`sources.kind`). Fixed here, not
    /// taken from UI names, because the wording is part of the header scheme.
    static func kindLabel(for sourceKind: String) -> String {
        switch sourceKind {
        case "appleNotes": "note"
        case "appleMail": "email"
        case "calendar": "calendar event"
        case "reminders": "reminder"
        case "contacts": "contact"
        case "browserProfile": "web page"
        case "messages": "message"
        case "photos": "photo"
        case "books": "book"
        case "folder": "file"
        case "gitRepository": "code repository"
        default: sourceKind.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// The stored form of a vector: raw little-endian Float32, scaled to unit
/// length when it is written, so cosine similarity is a plain dot product.
enum EmbeddingVectorCodec {
    static let formatVersion = "f32le-unit-v1"
    static let bytesPerComponent = MemoryLayout<Float>.size

    /// The vector scaled to length 1. A vector with no direction (all zeros,
    /// or any non-finite component) becomes all zeros, which scores 0 against
    /// everything.
    static func normalized(_ vector: [Float]) -> [Float] {
        var sumOfSquares: Float = 0
        vDSP_svesq(vector, 1, &sumOfSquares, vDSP_Length(vector.count))
        var length = sumOfSquares.squareRoot()
        guard length.isFinite, length > 0 else {
            return [Float](repeating: 0, count: vector.count)
        }
        var result = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &length, &result, 1, vDSP_Length(vector.count))
        return result
    }

    /// Normalises and encodes a vector for storage.
    static func encode(_ vector: [Float]) -> Data {
        let unit = normalized(vector)
        #if _endian(little)
        return unit.withUnsafeBufferPointer { Data(buffer: $0) }
        #else
        var data = Data(capacity: unit.count * bytesPerComponent)
        for value in unit {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
        #endif
    }

    /// Copies one stored vector into `destination`, which must have room for
    /// `byteCount / 4` components.
    static func decode(
        _ bytes: UnsafeRawPointer,
        byteCount: Int,
        into destination: UnsafeMutablePointer<Float>
    ) {
        #if _endian(little)
        UnsafeMutableRawPointer(destination).copyMemory(from: bytes, byteCount: byteCount)
        #else
        for index in 0..<(byteCount / bytesPerComponent) {
            let bits = bytes.loadUnaligned(fromByteOffset: index * bytesPerComponent, as: UInt32.self)
            destination[index] = Float(bitPattern: UInt32(littleEndian: bits))
        }
        #endif
    }

    static func decode(_ data: Data) -> [Float] {
        let count = data.count / bytesPerComponent
        guard count > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: count) { buffer, initializedCount in
            data.withUnsafeBytes { bytes in
                decode(bytes.baseAddress!, byteCount: count * bytesPerComponent, into: buffer.baseAddress!)
            }
            initializedCount = count
        }
    }
}

/// How much of a source's live index has a current vector. Counts only.
struct EmbeddingCoverage: Codable, Equatable, Sendable {
    var embeddedChunkCount: Int
    var liveChunkCount: Int
    /// Missing chunks the model could not embed on their own. They are set
    /// aside and retried later, so they are not waiting on the current pass.
    var skippedChunkCount: Int
    /// Set when the source holds more chunks than its embedding budget
    /// (`EmbeddingBudget`): how many of `liveChunkCount` are meant to get a
    /// vector. The others stay searchable by keyword only. Then
    /// `embeddedChunkCount` counts vectors within the budget.
    var budgetedChunkCount: Int?

    init(embeddedChunkCount: Int, liveChunkCount: Int, skippedChunkCount: Int = 0, budgetedChunkCount: Int? = nil) {
        self.embeddedChunkCount = embeddedChunkCount
        self.liveChunkCount = liveChunkCount
        self.skippedChunkCount = skippedChunkCount
        self.budgetedChunkCount = budgetedChunkCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        embeddedChunkCount = try container.decode(Int.self, forKey: .embeddedChunkCount)
        liveChunkCount = try container.decode(Int.self, forKey: .liveChunkCount)
        skippedChunkCount = try container.decodeIfPresent(Int.self, forKey: .skippedChunkCount) ?? 0
        budgetedChunkCount = try container.decodeIfPresent(Int.self, forKey: .budgetedChunkCount)
    }

    /// The chunks meant to have a vector: all live chunks, or the budget.
    var targetChunkCount: Int {
        budgetedChunkCount.map { min($0, liveChunkCount) } ?? liveChunkCount
    }

    /// True when the budget leaves some live chunks keyword-only.
    var isLimitedByBudget: Bool {
        targetChunkCount < liveChunkCount
    }

    var missingChunkCount: Int {
        max(0, targetChunkCount - embeddedChunkCount)
    }

    /// Missing chunks that an embedding pass will still pick up.
    var pendingChunkCount: Int {
        max(0, missingChunkCount - skippedChunkCount)
    }

    var isComplete: Bool {
        missingChunkCount == 0
    }
}

/// One chunk waiting for a vector: the text to embed, what the header is
/// built from, and where to store the result.
struct EmbeddingWorkItem: Equatable, Sendable {
    let chunkID: UUID
    let text: String
    var title = ""
    var date: Date?
    var sourceKind = ""
    /// The chunk's document's place in its source's embedding order, for a
    /// ranked (budgeted) source; nil otherwise.
    var priorityPosition: EmbeddingPriorityPosition?
}

/// One vector-search result: a live chunk and its raw cosine similarity
/// (-1...1) to the query vector.
struct VectorChunkMatch: Equatable, Sendable {
    let chunk: StoredChunk
    let cosineSimilarity: Float
}

/// The outcome of one vector search. An empty `matches` means different
/// things, and the other fields say which: nothing close was found among the
/// `searchedSourceIDs`, sources were still being read (`pendingSourceIDs`)
/// or left out by the memory cap (`skippedSourceIDs`), or the search could
/// not run (`failed`). A source in scope with no vectors under the
/// identifier is in none of the sets.
struct VectorSearchResult: Equatable, Sendable {
    /// Best first.
    var matches: [VectorChunkMatch] = []
    /// The closest chunks of each group of sources the search was asked to
    /// keep apart (connector kinds), best first. Empty when not grouped.
    var groupMatches: [String: [VectorChunkMatch]] = [:]
    var searchedSourceIDs: Set<UUID> = []
    var pendingSourceIDs: Set<UUID> = []
    var skippedSourceIDs: Set<UUID> = []
    var failed = false

    /// Counts only, for the retrieval trace.
    var summary: VectorSearchSummary {
        VectorSearchSummary(
            matchCount: matches.count,
            searchedSourceCount: searchedSourceIDs.count,
            pendingSourceCount: pendingSourceIDs.count,
            skippedSourceCount: skippedSourceIDs.count,
            failed: failed
        )
    }
}

/// What the semantic step of one retrieval covered, as counts only (no
/// source IDs, no text), so the retrieval trace and the eval can tell "no
/// close match" from "still loading", "over the memory cap" and "failed".
struct VectorSearchSummary: Equatable, Sendable {
    var matchCount = 0
    var searchedSourceCount = 0
    /// Sources still being read when the search stopped waiting.
    var pendingSourceCount = 0
    /// Sources left out by the vector index's memory cap.
    var skippedSourceCount = 0
    /// The question could not be embedded or searched; no vector result.
    var failed = false

    static let failed = VectorSearchSummary(failed: true)

    /// Every source that has vectors was searched.
    var isComplete: Bool {
        !failed && pendingSourceCount == 0 && skippedSourceCount == 0
    }
}
