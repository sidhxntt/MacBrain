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

    var missingChunkCount: Int {
        max(0, liveChunkCount - embeddedChunkCount)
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
