import Foundation

struct RetrievalEvidence: Codable, Equatable, Identifiable, Sendable {
    var id: String { citationID }
    let citationID: String
    let chunkID: UUID
    let sourceTitle: String
    let sourceType: String
    let sourcePath: String
    let sourceDate: Date?
    let excerpt: String
    let startOffset: Int
    let endOffset: Int
    let pageNumber: Int?
    let score: Double
    let sourceURL: URL?

    init(
        citationID: String,
        chunkID: UUID,
        sourceTitle: String,
        sourceType: String,
        sourcePath: String,
        sourceDate: Date?,
        excerpt: String,
        startOffset: Int,
        endOffset: Int,
        pageNumber: Int?,
        score: Double,
        sourceURL: URL? = nil
    ) {
        self.citationID = citationID
        self.chunkID = chunkID
        self.sourceTitle = sourceTitle
        self.sourceType = sourceType
        self.sourcePath = sourcePath
        self.sourceDate = sourceDate
        self.excerpt = excerpt
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.pageNumber = pageNumber
        self.score = score
        self.sourceURL = sourceURL
    }
}

struct EvidenceSearchResult: Equatable, Sendable {
    let evidence: [RetrievalEvidence]
    let isLowConfidence: Bool
    /// Every ranked retrieval candidate before per-source and budget
    /// truncation, best first. Identifiers and titles only; surfaced solely
    /// through an opt-in `RetrievalTraceSink`.
    var rankedCandidates: [RetrievalTraceItem] = []

    static let empty = Self(evidence: [], isLowConfidence: true)

    /// Evidence slots a follow-up may give to chunks its previous answer
    /// cited when fresh retrieval did not return them.
    static let maximumCarriedOverEvidence = 2

    /// Adds evidence the previous answer cited to this freshly retrieved
    /// result. Fresh evidence keeps its rank; cited chunks that fresh retrieval
    /// did not return are appended, at most `maximumCarried` of them, and they
    /// displace only the lowest-ranked fresh evidence beyond `limit`. Citation
    /// IDs are renumbered in the merged order.
    func carryingOver(
        _ cited: EvidenceSearchResult,
        limit: Int = 6,
        maximumCarried: Int = Self.maximumCarriedOverEvidence
    ) -> EvidenceSearchResult {
        let fresh = Set(evidence.map(\.chunkID))
        let carried = cited.evidence
            .filter { !fresh.contains($0.chunkID) }
            .prefix(max(0, min(maximumCarried, limit)))
        guard !carried.isEmpty else { return self }

        let merged = evidence.prefix(max(0, limit - carried.count)) + carried
        let carriedChunkIDs = Set(carried.map(\.chunkID))
        let ranked = Set(rankedCandidates.map(\.chunkID))
        return EvidenceSearchResult(
            evidence: merged.enumerated().map { index, item in
                item.renumbered(as: "S\(index + 1)")
            },
            isLowConfidence: evidence.isEmpty ? cited.isLowConfidence : isLowConfidence,
            rankedCandidates: rankedCandidates + cited.rankedCandidates.filter {
                carriedChunkIDs.contains($0.chunkID) && !ranked.contains($0.chunkID)
            }
        )
    }
}

private extension RetrievalEvidence {
    func renumbered(as citationID: String) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: citationID,
            chunkID: chunkID,
            sourceTitle: sourceTitle,
            sourceType: sourceType,
            sourcePath: sourcePath,
            sourceDate: sourceDate,
            excerpt: excerpt,
            startOffset: startOffset,
            endOffset: endOffset,
            pageNumber: pageNumber,
            score: score,
            sourceURL: sourceURL
        )
    }
}

struct RetrievalConfiguration: Sendable, Equatable {
    var candidateLimit: Int
    var contextCharacterBudget: Int
    var maximumEvidencePerSource: Int
    var lowConfidenceThreshold: Double

    init(candidateLimit: Int = 16, contextCharacterBudget: Int = 6_000, maximumEvidencePerSource: Int = 2, lowConfidenceThreshold: Double = 0.35) {
        self.candidateLimit = candidateLimit
        self.contextCharacterBudget = contextCharacterBudget
        self.maximumEvidencePerSource = maximumEvidencePerSource
        self.lowConfidenceThreshold = lowConfidenceThreshold
    }
}
