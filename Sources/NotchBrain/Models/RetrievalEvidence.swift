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
    /// The record's metadata as its connector stored it (sender, dates,
    /// location, …). `EvidencePromptFormatter` picks what the model is shown.
    let metadata: [String: String]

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
        sourceURL: URL? = nil,
        metadata: [String: String] = [:]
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
        self.metadata = metadata
    }
}

struct EvidenceSearchResult: Equatable, Sendable {
    let evidence: [RetrievalEvidence]
    let isLowConfidence: Bool
    /// Every ranked retrieval candidate before per-document and budget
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

    /// This result cut to what one prompt may carry: at most
    /// `maximumEvidenceItems` items whose excerpts total at most
    /// `maximumEvidenceCharacters`. Items stay in rank order and keep their
    /// citation IDs. The first excerpt that does not fit keeps its beginning,
    /// or is dropped when less than `minimumTruncatedCharacters` would remain;
    /// everything after it is dropped.
    ///
    /// Retrieval over the index already selects within these bounds. This is
    /// the guarantee for every path, applied before the evidence reaches the
    /// prompt and the trace.
    func fitting(_ budget: PromptBudgetPolicy = .standard) -> EvidenceSearchResult {
        var remaining = budget.maximumEvidenceCharacters
        var kept = [RetrievalEvidence]()
        for item in evidence.prefix(budget.maximumEvidenceItems) {
            if item.excerpt.count <= remaining {
                kept.append(item)
                remaining -= item.excerpt.count
                continue
            }
            if remaining >= budget.minimumTruncatedCharacters {
                kept.append(item.copy(excerpt: String(item.excerpt.prefix(remaining))))
            }
            break
        }
        guard kept != evidence else { return self }
        return EvidenceSearchResult(
            evidence: kept,
            isLowConfidence: isLowConfidence,
            rankedCandidates: rankedCandidates
        )
    }
}

private extension RetrievalEvidence {
    func renumbered(as citationID: String) -> RetrievalEvidence {
        copy(citationID: citationID)
    }

    func copy(citationID: String? = nil, excerpt: String? = nil) -> RetrievalEvidence {
        RetrievalEvidence(
            citationID: citationID ?? self.citationID,
            chunkID: chunkID,
            sourceTitle: sourceTitle,
            sourceType: sourceType,
            sourcePath: sourcePath,
            sourceDate: sourceDate,
            excerpt: excerpt ?? self.excerpt,
            startOffset: startOffset,
            endOffset: excerpt.map { startOffset + $0.utf16.count } ?? endOffset,
            pageNumber: pageNumber,
            score: score,
            sourceURL: sourceURL,
            metadata: metadata
        )
    }
}

struct RetrievalConfiguration: Sendable, Equatable {
    var candidateLimit: Int
    /// Characters of chunk text one result may carry. Chunks are passed whole,
    /// so this decides how many fit, not how much of each is shown.
    var contextCharacterBudget: Int
    /// Chunks one document may contribute, so a long document cannot fill the
    /// result while any number of documents of one connected source can appear.
    var maximumEvidencePerDocument: Int
    var lowConfidenceThreshold: Double

    init(
        candidateLimit: Int = 16,
        contextCharacterBudget: Int = PromptBudgetPolicy.standard.maximumEvidenceCharacters,
        maximumEvidencePerDocument: Int = 2,
        lowConfidenceThreshold: Double = 0.35
    ) {
        self.candidateLimit = candidateLimit
        self.contextCharacterBudget = contextCharacterBudget
        self.maximumEvidencePerDocument = maximumEvidencePerDocument
        self.lowConfidenceThreshold = lowConfidenceThreshold
    }
}
