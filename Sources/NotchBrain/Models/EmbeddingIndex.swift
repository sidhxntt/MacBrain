import Foundation

/// The one place that defines which stored vectors are current.
///
/// Every vector is written with `currentIdentifier(embeddingModel:)`, and the
/// backfill and coverage counts treat a vector stored under any other
/// identifier as missing. Changing what the identifier encodes (model, input
/// format, storage format) therefore re-embeds the whole index automatically.
enum EmbeddingIndex {
    static func currentIdentifier(embeddingModel: String) -> String {
        embeddingModel
    }
}

/// How much of a source's live index has a current vector. Counts only.
struct EmbeddingCoverage: Codable, Equatable, Sendable {
    var embeddedChunkCount: Int
    var liveChunkCount: Int
    /// Missing chunks the model could not embed on their own. They are set
    /// aside and retried later, so they are not waiting on the current pass.
    var skippedChunkCount: Int

    init(embeddedChunkCount: Int, liveChunkCount: Int, skippedChunkCount: Int = 0) {
        self.embeddedChunkCount = embeddedChunkCount
        self.liveChunkCount = liveChunkCount
        self.skippedChunkCount = skippedChunkCount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        embeddedChunkCount = try container.decode(Int.self, forKey: .embeddedChunkCount)
        liveChunkCount = try container.decode(Int.self, forKey: .liveChunkCount)
        skippedChunkCount = try container.decodeIfPresent(Int.self, forKey: .skippedChunkCount) ?? 0
    }

    var missingChunkCount: Int {
        max(0, liveChunkCount - embeddedChunkCount)
    }

    /// Missing chunks that an embedding pass will still pick up.
    var pendingChunkCount: Int {
        max(0, missingChunkCount - skippedChunkCount)
    }

    var isComplete: Bool {
        missingChunkCount == 0
    }
}

/// One chunk waiting for a vector: the text to embed and where to store it.
struct EmbeddingWorkItem: Equatable, Sendable {
    let chunkID: UUID
    let text: String
}
