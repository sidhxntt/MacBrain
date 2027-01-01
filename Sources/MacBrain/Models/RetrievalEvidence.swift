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
    /// The fused rank score (reciprocal rank fusion) the evidence was
    /// ordered by. Only comparable within one result.
    let score: Double
    let sourceURL: URL?
    /// The record's metadata as its connector stored it (sender, dates,
    /// location, …). `EvidencePromptFormatter` picks what the model is shown.
    let metadata: [String: String]
    /// The raw scores behind `score`, kept for the relevance gate, the
    /// confidence flag and the trace. `nil` when that search did not find
    /// this chunk (or did not run).
    var signals: RetrievalSignals = .none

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
        metadata: [String: String] = [:],
        signals: RetrievalSignals = .none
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
        self.signals = signals
    }
}

extension RetrievalEvidence {
    /// The metadata keys a kind's own connector dates its records by, in
    /// order of preference (as the typed connector queries read them):
    /// when the event starts, the mail was sent (or, without a sent date,
    /// received), the conversation's day, the reminder is due, the note was
    /// last edited, the page was visited, the photo was taken. Empty for a
    /// kind whose records carry no date of their own.
    static func ownDateKeys(of kind: SourceConnectorKind) -> [String] {
        switch kind {
        case .calendar: ["start"]
        case .appleMail: ["sentDate", "date"]
        case .messages: ["date"]
        case .reminders: ["due"]
        case .appleNotes: ["modified"]
        case .browserProfile: ["timestamp"]
        case .photos: ["created"]
        default: []
        }
    }

    /// Kinds whose own date is only when the record was last edited (a
    /// note): it says when something was written, not when it happened.
    static let editDatedKinds: Set<SourceConnectorKind> = [.appleNotes]

    /// When the record is dated by its connector's own keys
    /// (`ownDateKeys(of:)`, the first that holds a date). Never when the
    /// document was modified or created: a reminder with no due date has
    /// no date.
    var documentDate: Date? {
        guard let kind = SourceConnectorKind(rawValue: sourceType) else { return nil }
        return Self.ownDateKeys(of: kind).lazy.compactMap { key in
            self.metadata[key].flatMap(ConnectorMetadataDate.instant)
        }.first
    }

    /// Whether the record's own date is in `interval`; an event that lasts
    /// (a three-night stay) is dated on every day it covers.
    func isDated(in interval: DateInterval) -> Bool {
        guard let date = documentDate else { return false }
        if date >= interval.start, date < interval.end { return true }
        guard sourceType == SourceConnectorKind.calendar.rawValue, date < interval.start,
              let end = metadata["end"].flatMap(ConnectorMetadataDate.instant) else { return false }
        return end > interval.start
    }

    /// Whether the record's date is only an edit time (`editDatedKinds`).
    var isEditDated: Bool {
        SourceConnectorKind(rawValue: sourceType).map(Self.editDatedKinds.contains) ?? false
    }
}

extension RetrievalEvidence {
    private enum CodingKeys: String, CodingKey {
        case citationID, chunkID, sourceTitle, sourceType, sourcePath, sourceDate, excerpt
        case startOffset, endOffset, pageNumber, score, sourceURL, metadata, signals
    }

    /// Evidence encoded before `signals` existed decodes with no signals.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            citationID: try container.decode(String.self, forKey: .citationID),
            chunkID: try container.decode(UUID.self, forKey: .chunkID),
            sourceTitle: try container.decode(String.self, forKey: .sourceTitle),
            sourceType: try container.decode(String.self, forKey: .sourceType),
            sourcePath: try container.decode(String.self, forKey: .sourcePath),
            sourceDate: try container.decodeIfPresent(Date.self, forKey: .sourceDate),
            excerpt: try container.decode(String.self, forKey: .excerpt),
            startOffset: try container.decode(Int.self, forKey: .startOffset),
            endOffset: try container.decode(Int.self, forKey: .endOffset),
            pageNumber: try container.decodeIfPresent(Int.self, forKey: .pageNumber),
            score: try container.decode(Double.self, forKey: .score),
            sourceURL: try container.decodeIfPresent(URL.self, forKey: .sourceURL),
            metadata: try container.decodeIfPresent([String: String].self, forKey: .metadata) ?? [:],
            signals: try container.decodeIfPresent(RetrievalSignals.self, forKey: .signals) ?? .none
        )
    }
}

/// One keyword search's raw matches: the question's list and the focus list.
struct KeywordMatches: Equatable, Sendable {
    let query: String
    let focusQuery: String?
    let matches: [LexicalChunkMatch]
    let focus: [LexicalChunkMatch]
}

extension LexicalScorer: Codable {}

/// The raw relevance scores of one retrieved chunk. Scores from different
/// searches are on different scales and are never added together; fusion
/// uses ranks only (`HybridEvidenceRetriever`).
struct RetrievalSignals: Codable, Equatable, Sendable {
    /// The keyword score (`LexicalChunkMatch.bm25`, on `lexicalScorer`'s
    /// scale), or `nil` when keyword search did not find the chunk.
    var lexicalScore: Double?
    var lexicalScorer: LexicalScorer?
    /// Distinct query terms the chunk matched over the query's significant
    /// terms (0...1). `nil` when unknown (the `bm25()` fallback).
    var lexicalCoverage: Double?
    var matchedAllTerms = false
    /// A query term matched the title or metadata column.
    var titleOrMetadataMatched = false
    /// Significant terms of the keyword query (`LexicalChunkMatch.queryTermCount`).
    var queryTermCount: Int?
    /// Raw cosine similarity to the question (-1...1), or `nil` when vector
    /// search did not return the chunk.
    var cosineSimilarity: Double?

    static let none = RetrievalSignals()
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
    /// The best raw cosine the semantic step found in scope, before any
    /// floor; `nil` when no semantic step ran or it matched nothing.
    var topCosine: Double?
    /// True when the semantic step could not see every chunk in scope: it
    /// failed, sources were still loading or over the memory cap, or some
    /// in-scope chunks have no vector yet (`EmbeddingCoverage`). Without a
    /// semantic match this means "not known", never "nothing relevant".
    var semanticCoverageIncomplete = false
    /// The raw keyword lists behind this result, so a later hybrid search of
    /// the same question does not run them again.
    var keywordMatches: KeywordMatches?
    /// No evidence, and local search could not yet check everything: the
    /// model is told so (`StreamingChatResponder.incompleteLocalSearchNote`).
    var notesIncompleteLocalSearch = false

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
        return replacing(
            evidence: capped.enumerated().map { index, item in
                item.renumbered(as: "S\(index + 1)")
            },
            isLowConfidence: evidence.isEmpty || isLowConfidence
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
        return replacing(evidence: kept)
    }

    /// Only the items of `kept`, which must be items of this result, in the
    /// order given. Citation IDs, confidence and candidates are unchanged.
    func keeping(_ kept: [RetrievalEvidence]) -> EvidenceSearchResult {
        guard kept != evidence else { return self }
        return replacing(evidence: kept)
    }

    /// This result with other evidence (and confidence); every other field,
    /// candidates and semantic coverage included, is kept.
    func replacing(evidence: [RetrievalEvidence], isLowConfidence: Bool? = nil) -> EvidenceSearchResult {
        var result = EvidenceSearchResult(
            evidence: evidence,
            isLowConfidence: isLowConfidence ?? self.isLowConfidence,
            rankedCandidates: rankedCandidates,
            semanticSearch: semanticSearch
        )
        result.topCosine = topCosine
        result.semanticCoverageIncomplete = semanticCoverageIncomplete
        result.keywordMatches = keywordMatches
        result.notesIncompleteLocalSearch = notesIncompleteLocalSearch
        return result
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
            metadata: metadata,
            signals: signals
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
    /// `k` of reciprocal rank fusion: a candidate scores `1 / (k + rank)` in
    /// every list that ranks it. 60 is the usual value (Cormack et al. 2009).
    var fusionRankConstant: Double
    /// A vector match below this cosine is not a candidate at all: nearest
    /// neighbours always exist, and this keeps the plainly unrelated ones out
    /// of the fused list.
    var semanticCandidateFloor: Double
    /// The top cosine at which meaning alone may activate local evidence for
    /// a personal or source-scoped question (`EvidenceAcceptancePolicy`).
    var semanticAcceptanceThreshold: Double
    /// The cosine a chunk needs to be accepted by meaning for a question
    /// that is neither personal nor scoped but refers to something of the
    /// user's life by a definite noun ("When does the landlord want the
    /// deposit?"); the chunk must also hold one of the question's distinctive
    /// words. At the same-fact level of the fixtures (0.82 same fact, 0.70
    /// paraphrase), so a paraphrase of a broad topic never passes.
    var strictSemanticAcceptanceThreshold: Double
    /// How much closer in meaning than every note named after a topic or
    /// newsletter a record must be for the strict tier to read it for a
    /// lookup tied to it (`EvidenceAcceptancePolicy.evaluateStrictSemantic`):
    /// a question whose nearest source is a note about its topic is about
    /// the topic. Small, since it only has to break ties; to be re-tuned
    /// from the cosines the eval records.
    var strictTopicMargin: Double
    /// Evidence is "sufficient" (not low confidence) when a selected chunk
    /// reaches this cosine, or when keyword search matched it strongly
    /// (`confidentLexicalCoverage`).
    var confidentSemanticSimilarity: Double
    /// Share of the question's significant terms one chunk must match for a
    /// keyword hit to count as strong; a chunk that matched every term always
    /// counts.
    var confidentLexicalCoverage: Double
    /// Share of the shorter chunk's word 5-grams found in an already selected
    /// chunk of another document at which the chunk is a near duplicate (a
    /// quoted mail thread) and gives its slot away.
    var nearDuplicateContainment: Double
    /// Graph expansion adds chunks that share any entity with a candidate,
    /// unordered (handoff 6.6). Off until the eval shows it helps.
    var graphExpansionEnabled: Bool
    /// Federated candidate generation: when the sources in scope are of more
    /// than one connector kind, each kind also gets its own meaning-based
    /// list of `candidateLimit`, and each small kind its own keyword list,
    /// fused beside the global lists. Over a large index the global lists
    /// fill with long mail and folder chunks, and a note, reminder or
    /// message that ranks first within its own kind falls out of both.
    var federatedRetrievalEnabled: Bool
    /// A connector kind gets its own keyword list when it holds at most this
    /// share of the chunks in scope. A larger kind already fills the global
    /// keyword list, and ranking it again on its own would cost as much as
    /// the global search and only count its chunks twice.
    var federatedKeywordKindShare: Double
    /// Kinds get their own keyword lists smallest first, only while their
    /// chunks together hold at most this share of the scope. The pass that
    /// ranks them scores every match in those kinds, so this bounds its
    /// cost even when no kind dominates and every kind is under
    /// `federatedKeywordKindShare`.
    var federatedKeywordTotalShare: Double
    /// Source kinds (`StoredSource.kind`) whose chunks count as bulk
    /// (`SourceConnectorKind.holdsBulkArchive`).
    var bulkSourceKinds: Set<String>
    /// Share of the evidence slots bulk chunks keep while chunks of other
    /// kinds that match the question in their own right
    /// (`HybridEvidenceRetriever.isCompetitive`) are waiting for one: at 0.5,
    /// 3 of 6. A slot no such chunk can take goes back to the next bulk
    /// chunk, so a question answered by mail still gets every slot.
    var bulkEvidenceShare: Double
    /// Slots one recurring bulk document may hold: documents of a bulk kind
    /// that share a normalised title and sender (a weekly digest, a
    /// notification mail sent a hundred times) count as one, and only this
    /// many of their strongest raw matches, newest first among equals,
    /// take a slot (`HybridEvidenceRetriever.collapsingRecurringDocuments`).
    /// Documents without a sender (files, pages) are never collapsed.
    var maximumEvidencePerRecurringTitle: Int
    /// Chunks the leading record may offer before other documents' first
    /// chunks, when the hybrid search offers one chunk per document first
    /// (`HybridEvidenceRetriever.documentsFirst`). The leading record is
    /// the first candidate when it is of a non-bulk kind, or else the first
    /// non-bulk document whose strongest chunk matches the question in its
    /// own right. A note's answer is often in its second chunk while its
    /// first fills the note's one slot (scale diagnosis 3, RC5). Still
    /// bounded by `maximumEvidencePerDocument`; 1 or less turns this off.
    /// A short leading record is shown whole instead
    /// (`wholeLeadingRecordCharacters`).
    var leadingRecordChunks: Int
    /// The leading record (see `leadingRecordChunks`) is shown whole, as
    /// one evidence block in place of its chunks, when its whole text has
    /// at most this many characters (and fits `contextCharacterBudget`).
    /// Which of a note's chunks to offer is chosen by the share of the
    /// question's words each holds, and a paraphrased question leaves the
    /// chunk holding the fact with the lowest share: in a six-chunk note of
    /// 5,590 characters it was never shown (final diagnosis, RC-A). Longer
    /// records offer `leadingRecordChunks` chunks. The block carries the
    /// best signals of the record's candidate chunks it holds, so the
    /// relevance gate's meaning checks see the closest one's cosine.
    /// 0 turns this off.
    var wholeLeadingRecordCharacters: Int
    /// Chunks of a recurring bulk document's copies that one extra keyword
    /// search reads when no copy among the candidates holds every word of
    /// the question: the words the copies' shared title and sender do not
    /// hold, searched within the copies' sources
    /// (`HybridEvidenceRetriever.probeRecurringInstances`). Over a hundred
    /// copies of one notification, the one or two holding the fact are
    /// often not candidates at all. 0 turns this off.
    var recurringInstanceProbeLimit: Int

    /// Chunks one document may contribute by default.
    static let standardMaximumEvidencePerDocument = 2

    /// Thresholds are starting points derived from the synthetic fixtures in
    /// `HybridRelevanceGateTests` (cosines: same fact 0.82, paraphrase 0.70,
    /// same broad topic 0.50, unrelated 0.15). Acceptance (0.60) sits between
    /// paraphrase and broad topic; the candidate floor (0.45) just below broad
    /// topic; "confident" (0.72) just above paraphrase; the strict tier
    /// (0.75) between paraphrase and same fact. They are to be
    /// re-tuned from the real-data eval, which records the top cosine per
    /// question (`RetrievalGateTrace`).
    init(
        candidateLimit: Int = 16,
        contextCharacterBudget: Int = PromptBudgetPolicy.standard.maximumEvidenceCharacters,
        maximumEvidencePerDocument: Int = Self.standardMaximumEvidencePerDocument,
        fusionRankConstant: Double = 60,
        semanticCandidateFloor: Double = 0.45,
        semanticAcceptanceThreshold: Double = 0.60,
        strictSemanticAcceptanceThreshold: Double = 0.70,
        strictTopicMargin: Double = 0.02,
        confidentSemanticSimilarity: Double = 0.72,
        confidentLexicalCoverage: Double = 0.6,
        nearDuplicateContainment: Double = 0.8,
        graphExpansionEnabled: Bool = false,
        federatedRetrievalEnabled: Bool = true,
        federatedKeywordKindShare: Double = 0.10,
        federatedKeywordTotalShare: Double = 0.25,
        bulkSourceKinds: Set<String> = Set(SourceConnectorKind.allCases.filter(\.holdsBulkArchive).map(\.rawValue)),
        bulkEvidenceShare: Double = 0.5,
        maximumEvidencePerRecurringTitle: Int = 2,
        leadingRecordChunks: Int = 2,
        wholeLeadingRecordCharacters: Int = 6_000,
        recurringInstanceProbeLimit: Int = 64
    ) {
        self.candidateLimit = candidateLimit
        self.contextCharacterBudget = contextCharacterBudget
        self.maximumEvidencePerDocument = maximumEvidencePerDocument
        self.fusionRankConstant = fusionRankConstant
        self.semanticCandidateFloor = semanticCandidateFloor
        self.strictSemanticAcceptanceThreshold = strictSemanticAcceptanceThreshold
        self.strictTopicMargin = strictTopicMargin
        self.semanticAcceptanceThreshold = semanticAcceptanceThreshold
        self.confidentSemanticSimilarity = confidentSemanticSimilarity
        self.confidentLexicalCoverage = confidentLexicalCoverage
        self.nearDuplicateContainment = nearDuplicateContainment
        self.graphExpansionEnabled = graphExpansionEnabled
        self.federatedRetrievalEnabled = federatedRetrievalEnabled
        self.federatedKeywordKindShare = federatedKeywordKindShare
        self.federatedKeywordTotalShare = federatedKeywordTotalShare
        self.bulkSourceKinds = bulkSourceKinds
        self.bulkEvidenceShare = bulkEvidenceShare
        self.maximumEvidencePerRecurringTitle = maximumEvidencePerRecurringTitle
        self.leadingRecordChunks = leadingRecordChunks
        self.wholeLeadingRecordCharacters = wholeLeadingRecordCharacters
        self.recurringInstanceProbeLimit = recurringInstanceProbeLimit
    }

    static let standard = RetrievalConfiguration()
}
