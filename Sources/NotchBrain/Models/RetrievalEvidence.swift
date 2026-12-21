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

    /// Adds chunks the previous answer cited to this freshly retrieved result.
    /// Only for a true follow-up; a question that stands on its own carries
    /// nothing. The rule:
    ///
    /// - Fresh evidence keeps its order and at least `limit - maximumCarried`
    ///   slots.
    /// - A cited chunk is carried only when the fresh evidence holds nothing
    ///   from the same document.
    /// - At most `maximumCarried` chunks are carried, and they come after the
    ///   fresh evidence.
    /// - Evidence made of carried chunks alone is low confidence: this
    ///   question's own search found nothing acceptable.
    /// - `rankedCandidates` stay those of the fresh search, so ranking metrics
    ///   describe the search and not the carry-over.
    ///
    /// Citation IDs are renumbered in the merged order.
    func carryingOver(
        _ cited: EvidenceSearchResult,
        limit: Int = 6,
        maximumCarried: Int = Self.maximumCarriedOverEvidence
    ) -> EvidenceSearchResult {
        let freshDocuments = Set(evidence.map(documentKey))
        let carried = cited.evidence
            .filter { !freshDocuments.contains(cited.documentKey(of: $0)) }
            .prefix(max(0, min(maximumCarried, limit)))
        guard !carried.isEmpty else { return self }

        let merged = evidence.prefix(max(0, limit - carried.count)) + carried
        return EvidenceSearchResult(
            evidence: merged.enumerated().map { index, item in
                item.renumbered(as: "S\(index + 1)")
            },
            isLowConfidence: evidence.isEmpty || isLowConfidence,
            rankedCandidates: rankedCandidates
        )
    }

    /// The document `item` belongs to, or the chunk itself when the result
    /// does not know its document.
    private func documentKey(of item: RetrievalEvidence) -> UUID {
        rankedCandidates.first { $0.chunkID == item.chunkID }?.documentID ?? item.chunkID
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
