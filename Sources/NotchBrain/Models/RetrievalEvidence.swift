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
    /// What the semantic (vector) step covered, counts only; `nil` when no
    /// semantic step ran for this result.
    var semanticSearch: VectorSearchSummary?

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
    ///   from the same document (same document ID, or same reference when a
    ///   result does not know the document).
    /// - At most `maximumCarried` chunks are carried, and they come after the
    ///   fresh evidence.
    /// - No document has more than `maximumPerDocument` chunks in the merged
    ///   evidence; a carried chunk over the cap gives way.
    /// - Evidence made of carried chunks alone is low confidence: this
    ///   question's own search found nothing acceptable.
    /// - `rankedCandidates` stay those of the fresh search, so ranking metrics
    ///   describe the search and not the carry-over.
    ///
    /// Citation IDs are renumbered in the merged order.
    func carryingOver(
        _ cited: EvidenceSearchResult,
        limit: Int = PromptBudgetPolicy.standard.maximumEvidenceItems,
        maximumCarried: Int = Self.maximumCarriedOverEvidence,
        maximumPerDocument: Int = RetrievalConfiguration.standardMaximumEvidencePerDocument
    ) -> EvidenceSearchResult {
        // An item's document, as whichever result knows it, and its
        // reference: two items share a document when either matches.
        let documentKeys = { (item: RetrievalEvidence) -> Set<String> in
            var keys = Set<String>()
            let known = [documentKey(of: item), cited.documentKey(of: item)].first { $0 != item.chunkID }
            keys.insert("document:" + (known ?? item.chunkID).uuidString)
            if !item.sourcePath.isEmpty { keys.insert("reference:" + item.sourcePath) }
            return keys
        }
        let freshDocuments = evidence.reduce(into: Set<String>()) { $0.formUnion(documentKeys($1)) }
        let carried = cited.evidence
            .filter { freshDocuments.isDisjoint(with: documentKeys($0)) }
            .prefix(max(0, min(maximumCarried, limit)))
        guard !carried.isEmpty else { return self }

        // The per-document cap holds for the merged list too.
        var perDocument = [String: Int]()
        let capped = (evidence.prefix(max(0, limit - carried.count)) + carried).filter { item in
            let keys = documentKeys(item)
            guard keys.allSatisfy({ perDocument[$0, default: 0] < maximumPerDocument }) else { return false }
            for key in keys { perDocument[key, default: 0] += 1 }
            return true
        }
        return EvidenceSearchResult(
            evidence: capped.enumerated().map { index, item in
                item.renumbered(as: "S\(index + 1)")
            },
            isLowConfidence: evidence.isEmpty || isLowConfidence,
            rankedCandidates: rankedCandidates,
            semanticSearch: semanticSearch
        )
    }

    /// This result cut to what one retrieval may hand the prompt: at most
    /// `maximumEvidenceItems` items whose excerpts total at most
    /// `maximumEvidenceCharacters`. Items stay in rank order, whole, and keep
    /// their citation IDs; one that does not fit what is left is skipped for
    /// a lower-ranked one that does. Only an excerpt longer than the whole
    /// budget, ranked first, is cut, and its cut is marked.
    ///
    /// Retrieval over the index already selects within these bounds. This is
    /// the guarantee for every path, applied before the evidence reaches the
    /// prompt and the trace. The prompt then keeps as many of these blocks as
    /// its token budget allows (`PromptBudgetPolicy.assemble`).
    func fitting(_ budget: PromptBudgetPolicy = .standard) -> EvidenceSearchResult {
        var remaining = budget.maximumEvidenceCharacters
        var kept = [RetrievalEvidence]()
        for item in evidence where kept.count < budget.maximumEvidenceItems {
            if item.excerpt.count <= remaining {
                kept.append(item)
                remaining -= item.excerpt.count
            } else if kept.isEmpty, item.excerpt.count > budget.maximumEvidenceCharacters {
                let marker = PromptBudgetPolicy.truncationMarker
                let excerpt = String(item.excerpt.prefix(remaining - marker.count)) + marker
                kept.append(item.copy(excerpt: excerpt))
                remaining = 0
            }
        }
        guard kept != evidence else { return self }
        return EvidenceSearchResult(
            evidence: kept,
            isLowConfidence: isLowConfidence,
            rankedCandidates: rankedCandidates,
            semanticSearch: semanticSearch
        )
    }

    /// Only the items of `kept`, which must be items of this result, in the
    /// order given. Citation IDs, confidence and candidates are unchanged.
    func keeping(_ kept: [RetrievalEvidence]) -> EvidenceSearchResult {
        guard kept != evidence else { return self }
        return EvidenceSearchResult(
            evidence: kept,
            isLowConfidence: isLowConfidence,
            rankedCandidates: rankedCandidates,
            semanticSearch: semanticSearch
        )
    }

    /// The document `item` belongs to, or the chunk itself when the result
    /// does not know its document.
    private func documentKey(of item: RetrievalEvidence) -> UUID {
        rankedCandidates.first { $0.chunkID == item.chunkID }?.documentID ?? item.chunkID
    }
}

extension RetrievalEvidence {
    /// The same evidence with a shorter excerpt, as the prompt sends it.
    func replacingExcerpt(with excerpt: String) -> RetrievalEvidence {
        copy(excerpt: excerpt)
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

    /// Chunks one document may contribute by default.
    static let standardMaximumEvidencePerDocument = 2

    init(
        candidateLimit: Int = 16,
        contextCharacterBudget: Int = PromptBudgetPolicy.standard.maximumEvidenceCharacters,
        maximumEvidencePerDocument: Int = Self.standardMaximumEvidencePerDocument,
        lowConfidenceThreshold: Double = 0.35
    ) {
        self.candidateLimit = candidateLimit
        self.contextCharacterBudget = contextCharacterBudget
        self.maximumEvidencePerDocument = maximumEvidencePerDocument
        self.lowConfidenceThreshold = lowConfidenceThreshold
    }
}
