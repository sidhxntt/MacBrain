import Foundation

/// Finds the chunks a question's answer may be built from.
///
/// Keyword and meaning-based (vector) candidates are gathered together and
/// fused by reciprocal rank fusion: a candidate scores `1 / (k + rank)` in
/// every list that ranks it (`RetrievalConfiguration.fusionRankConstant`).
/// Fusion uses ranks only, because BM25 and cosine are on unrelated scales;
/// the raw scores travel with each candidate (`RetrievalSignals`) so the
/// relevance gate (`EvidenceAcceptancePolicy`) and the confidence flag can
/// judge them on their own scales.
actor HybridEvidenceRetriever {
    private let database: NotchBrainDatabase
    private let provider: (any InferenceProvider)?
    private let embeddingModel: String
    private let configuration: RetrievalConfiguration

    /// Weight of the list searched for a follow-up's own new words
    /// (`focusQuery`), so they are not outranked by the words of the question
    /// it continues.
    static let focusListWeight = 2.0
    /// Weight of graph-related chunks, when graph expansion is on.
    static let graphListWeight = 0.5

    init(database: NotchBrainDatabase, provider: (any InferenceProvider)? = nil, embeddingModel: String = "", configuration: RetrievalConfiguration = .init()) {
        self.database = database
        self.provider = provider
        self.embeddingModel = embeddingModel
        self.configuration = configuration
    }

    /// Keyword and vector search together.
    ///
    /// - Parameters:
    ///   - focusQuery: Words of a follow-up that are new to the conversation;
    ///     searched as their own keyword list and weighted up in fusion.
    ///   - reportsCoverage: When the vector search finds nothing at the
    ///     acceptance threshold, also check whether every in-scope chunk has
    ///     a vector (`semanticCoverageIncomplete`), so the caller never reads
    ///     an index still being built as "nothing relevant".
    func search(
        _ query: String,
        limit: Int = PromptBudgetPolicy.standard.maximumEvidenceItems,
        sourceIDs: Set<UUID>? = nil,
        focusQuery: String? = nil,
        reportsCoverage: Bool = false,
        keywordMatches: KeywordMatches? = nil,
        missingVectors: (@Sendable (Set<UUID>?) async throws -> Bool)? = nil
    ) async throws -> EvidenceSearchResult {
        let normalized = query.normalizedRetrievalQuery
        guard !normalized.isEmpty, sourceIDs?.isEmpty != true else { return .empty }
        let candidateLimit = max(limit, configuration.candidateLimit)
        let lexical: [LexicalChunkMatch]
        let focus: [LexicalChunkMatch]
        if let keywordMatches, keywordMatches.query == query, keywordMatches.focusQuery == focusQuery {
            // The keyword stage already ran this search; its matches are
            // re-checked against the sources allowed now.
            let allowed = { (match: LexicalChunkMatch) in sourceIDs?.contains(match.chunk.sourceID) ?? true }
            lexical = keywordMatches.matches.filter(allowed)
            focus = keywordMatches.focus.filter(allowed)
        } else {
            lexical = try await database.searchLexicalChunks(
                matching: normalized,
                limit: candidateLimit,
                sourceIDs: sourceIDs
            )
            focus = try await focusMatches(focusQuery, limit: candidateLimit, sourceIDs: sourceIDs)
        }
        let semanticSearch: VectorSearchResult
        do {
            guard let provider else { throw LexicalOnlySearchError() }
            // The question is embedded as typed (the punctuation-free form is
            // for keyword search) with the model's query prefix, and compared
            // only with vectors stored under the matching index identifier.
            let query = try await EmbeddingQuery.prepare(question: query, embeddingModel: embeddingModel, using: provider)
            semanticSearch = try await database.nearestChunkMatches(to: query, limit: candidateLimit, sourceIDs: sourceIDs)
        } catch {
            semanticSearch = VectorSearchResult(failed: true)
        }

        var fusion = Fusion(rankConstant: configuration.fusionRankConstant)
        try await add(lexical, weight: 1, to: &fusion)
        try await add(focus, weight: Self.focusListWeight, to: &fusion, recordsSignals: false)
        // Nearest neighbours always exist; the plainly unrelated ones are
        // not candidates.
        let semantic = semanticSearch.matches.filter {
            Double($0.cosineSimilarity) >= configuration.semanticCandidateFloor
        }
        let semanticRanks = Self.sharedRanks(semantic.map { Double($0.cosineSimilarity) })
        for (match, rank) in zip(semantic, semanticRanks) {
            let cosine = Double(match.cosineSimilarity)
            try await fusion.add(match.chunk, rank: rank, weight: 1, database: database) {
                $0.cosineSimilarity = max($0.cosineSimilarity ?? -1, cosine)
            }
        }
        if configuration.graphExpansionEnabled {
            let graph = try await database.graphRelatedChunks(
                to: fusion.chunkIDs,
                limit: min(4, candidateLimit),
                sourceIDs: sourceIDs
            )
            for (rank, chunk) in graph.enumerated() {
                try await fusion.add(chunk, rank: rank, weight: Self.graphListWeight, database: database) { _ in }
            }
        }

        var result = makeResult(from: fusion, limit: limit)
        result.semanticSearch = semanticSearch.summary
        result.topCosine = semanticSearch.matches.first.map { Double($0.cosineSimilarity) }
        // A source over the vector memory cap is a configured state, not
        // "not indexed yet"; only a failed search or sources still loading are.
        result.semanticCoverageIncomplete = semanticSearch.failed || !semanticSearch.pendingSourceIDs.isEmpty
        if reportsCoverage, !result.semanticCoverageIncomplete,
           (result.topCosine ?? -1) < configuration.semanticAcceptanceThreshold {
            do {
                if let missingVectors {
                    result.semanticCoverageIncomplete = try await missingVectors(sourceIDs)
                } else {
                    result.semanticCoverageIncomplete = try await hasChunksWithoutVectors(in: sourceIDs)
                }
            } catch {
                // Unknown coverage is never "complete, nothing found".
                result.semanticCoverageIncomplete = true
            }
        }
        return result
    }

    /// Exact token retrieval used as the activation gate for ambiguous local
    /// questions. This path intentionally performs no embedding request and no
    /// graph expansion.
    func searchLexical(
        _ query: String,
        limit: Int = PromptBudgetPolicy.standard.maximumEvidenceItems,
        sourceIDs: Set<UUID>? = nil,
        focusQuery: String? = nil
    ) async throws -> EvidenceSearchResult {
        let normalized = query.normalizedRetrievalQuery
        guard !normalized.isEmpty else { return .empty }
        let candidateLimit = max(limit, configuration.candidateLimit)
        let lexical = try await database.searchLexicalChunks(
            matching: normalized,
            limit: candidateLimit,
            sourceIDs: sourceIDs
        )
        let focus = try await focusMatches(focusQuery, limit: candidateLimit, sourceIDs: sourceIDs)
        var fusion = Fusion(rankConstant: configuration.fusionRankConstant)
        try await add(lexical, weight: 1, to: &fusion)
        try await add(focus, weight: Self.focusListWeight, to: &fusion, recordsSignals: false)
        var result = makeResult(from: fusion, limit: limit)
        result.keywordMatches = KeywordMatches(query: query, focusQuery: focusQuery, matches: lexical, focus: focus)
        return result
    }

    /// Evidence for specific chunks, in the order given, so a follow-up can be
    /// shown the source text its previous answer cited. Chunks that no longer
    /// exist or lie outside `sourceIDs` are left out. No search runs.
    func evidence(
        forChunkIDs chunkIDs: [UUID],
        sourceIDs: Set<UUID>
    ) async throws -> EvidenceSearchResult {
        var seen = Set<UUID>()
        let requested = Array(
            chunkIDs.filter { seen.insert($0).inserted }.prefix(configuration.candidateLimit)
        )
        var candidates = [Candidate]()
        for chunk in try await database.chunks(ids: requested) where sourceIDs.contains(chunk.sourceID) {
            guard let document = try await database.document(id: chunk.documentID), !document.isDeleted,
                  let source = try await database.source(id: chunk.sourceID) else { continue }
            candidates.append(Candidate(chunk: chunk, document: document, source: source, order: candidates.count))
        }
        return EvidenceSearchResult(
            evidence: candidates.enumerated().map { index, candidate in
                makeEvidence(candidate, citationID: "S\(index + 1)")
            },
            isLowConfidence: false,
            rankedCandidates: candidates.map(traceItem)
        )
    }

    private func focusMatches(
        _ focusQuery: String?,
        limit: Int,
        sourceIDs: Set<UUID>?
    ) async throws -> [LexicalChunkMatch] {
        guard let focus = focusQuery?.normalizedRetrievalQuery, !focus.isEmpty else { return [] }
        return try await database.searchLexicalChunks(matching: focus, limit: limit, sourceIDs: sourceIDs)
    }

    /// Whether any chunk in scope has no vector under the current identifier
    /// (never embedded, or the backfill has not reached it yet).
    private func hasChunksWithoutVectors(in sourceIDs: Set<UUID>?) async throws -> Bool {
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel)
        if let sourceIDs {
            return try await !database.sourceIDsMissingVectors(indexIdentifier: identifier, sourceIDs: sourceIDs).isEmpty
        }
        return try await database.embeddingCoverage(indexIdentifier: identifier).values.contains { $0.pendingChunkCount > 0 }
    }

    /// Adds one keyword list. The focus list (`recordsSignals: false`) only
    /// moves ranks: its scores and coverage describe a few words, not the
    /// question, so they are not the chunk's keyword signals.
    private func add(
        _ matches: [LexicalChunkMatch],
        weight: Double,
        to fusion: inout Fusion,
        recordsSignals: Bool = true
    ) async throws {
        for (match, rank) in zip(matches, Self.sharedRanks(matches.map(\.bm25))) {
            try await fusion.add(match.chunk, rank: rank, weight: weight, database: database) { signals in
                guard recordsSignals else { return }
                signals.lexicalScore = max(signals.lexicalScore ?? 0, match.bm25)
                signals.lexicalScorer = match.scorer
                signals.matchedAllTerms = signals.matchedAllTerms || match.matchedAllTerms
                signals.queryTermCount = match.queryTermCount
                if let columns = match.columns, columns.titleTerms + columns.metaTerms > 0 {
                    signals.titleOrMetadataMatched = true
                }
                if let columns = match.columns, match.queryTermCount > 0 {
                    let coverage = Double(columns.matchedTerms) / Double(match.queryTermCount)
                    signals.lexicalCoverage = max(signals.lexicalCoverage ?? 0, coverage)
                } else if match.matchedAllTerms {
                    signals.lexicalCoverage = 1
                }
            }
        }
    }

    private func makeResult(from fusion: Fusion, limit: Int) -> EvidenceSearchResult {
        let ranked = fusion.ranked
        var selected = [Candidate]()
        var represented = [(documentID: UUID, shingles: Set<Int>)]()
        for candidate in ranked where selected.count < limit {
            // The cap is per document, not per connected source: one
            // mailbox or notes account may fill every slot, one long
            // document may not.
            guard selected.filter({ $0.chunk.documentID == candidate.chunk.documentID }).count < configuration.maximumEvidencePerDocument else { continue }
            guard !selected.contains(where: { $0.chunk.documentID == candidate.chunk.documentID && abs($0.chunk.startOffset - candidate.chunk.startOffset) < 160 }) else { continue }
            // Chunks are passed whole. One that does not fit the budget
            // left is skipped in favour of a lower-ranked one that does.
            let currentCharacters = selected.reduce(0) { $0 + excerpt(of: $1.chunk).count }
            guard currentCharacters + excerpt(of: candidate.chunk).count <= configuration.contextCharacterBudget else { continue }
            // A quoted mail thread repeats the message it answers: the copy
            // in another document gives its slot to something new.
            // A copy of a copy is a copy too: dropped duplicates stay on the
            // list the next candidates are compared with.
            // Whichever copy ranks first: a reply that quotes a chosen
            // message is a copy too when the quote is most of it.
            let own = Self.shingles(of: candidate.chunk.text)
            let isDuplicate = represented.contains { other in
                other.documentID != candidate.chunk.documentID
                    && (Self.isContained(own, in: other.shingles, threshold: configuration.nearDuplicateContainment)
                        || Self.quotesMostly(own, other.shingles, threshold: configuration.nearDuplicateContainment))
            }
            represented.append((candidate.chunk.documentID, own))
            guard !isDuplicate else { continue }
            selected.append(candidate)
        }

        let evidence = selected.enumerated().map { index, candidate in
            makeEvidence(candidate, citationID: "S\(index + 1)")
        }
        // Confidence comes from the raw scores, never from fused rank: the
        // first candidate is always ranked first.
        let isConfident = selected.contains { candidate in
            let signals = candidate.signals
            return signals.matchedAllTerms
                || (signals.lexicalCoverage ?? 0) >= configuration.confidentLexicalCoverage
                || (signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity
        }
        return EvidenceSearchResult(
            evidence: evidence,
            isLowConfidence: evidence.isEmpty || !isConfident,
            rankedCandidates: ranked.map(traceItem)
        )
    }

    /// The chunk's whole text. Only a chunk longer than the entire budget is
    /// cut, to the budget.
    private func excerpt(of chunk: StoredChunk) -> Substring {
        chunk.text.prefix(max(1, configuration.contextCharacterBudget))
    }

    private func makeEvidence(_ candidate: Candidate, citationID: String) -> RetrievalEvidence {
        let excerpt = excerpt(of: candidate.chunk)
        let location = CitationSourceLocation.resolve(
            sourceType: candidate.source.kind,
            externalID: candidate.document.externalID,
            metadata: candidate.document.metadata
        )
        return RetrievalEvidence(
            citationID: citationID, chunkID: candidate.chunk.id,
            sourceTitle: candidate.document.title, sourceType: candidate.source.kind,
            sourcePath: location.reference,
            sourceDate: candidate.document.modifiedAt ?? candidate.document.createdAt,
            excerpt: excerpt.trimmingCharacters(in: .whitespacesAndNewlines),
            startOffset: candidate.chunk.startOffset,
            endOffset: candidate.chunk.startOffset + excerpt.utf16.count,
            pageNumber: candidate.chunk.pageNumber,
            score: candidate.score,
            sourceURL: location.url,
            metadata: candidate.document.metadata,
            signals: candidate.signals
        )
    }

    private func traceItem(_ candidate: Candidate) -> RetrievalTraceItem {
        RetrievalTraceItem(
            chunkID: candidate.chunk.id,
            documentID: candidate.document.id,
            sourceID: candidate.source.id,
            connectorKind: candidate.source.kind,
            documentTitle: candidate.document.title
        )
    }

    // MARK: Near duplicates

    /// Hashes of the text's word 5-grams (lowercased letters and digits).
    static func shingles(of text: String, size: Int = 5) -> Set<Int> {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard words.count >= size else {
            return words.isEmpty ? [] : [words.joined(separator: " ").hashValue]
        }
        var result = Set<Int>()
        for start in 0...(words.count - size) {
            result.insert(words[start..<(start + size)].joined(separator: " ").hashValue)
        }
        return result
    }

    /// Zero-based ranks of a list sorted best first, where equal raw scores
    /// share the better rank ("1, 2, 2, 4"): the order a search returns
    /// tied items in says nothing, so it must not move fused ranks.
    static func sharedRanks(_ scores: [Double]) -> [Int] {
        var ranks = [Int]()
        ranks.reserveCapacity(scores.count)
        for index in scores.indices {
            ranks.append(index > 0 && scores[index] == scores[index - 1] ? ranks[index - 1] : index)
        }
        return ranks
    }

    /// `candidate` holds `quoted` and adds less of its own than it repeats:
    /// "Signed and sent. > Sounds good. > <the message>". A long answer to
    /// a short question it quotes is not a copy.
    static func quotesMostly(_ candidate: Set<Int>, _ quoted: Set<Int>, threshold: Double) -> Bool {
        guard isContained(quoted, in: candidate, threshold: threshold) else { return false }
        let repeated = candidate.intersection(quoted).count
        return candidate.count - repeated < repeated
    }

    /// True when at least `threshold` of `candidate`'s shingles are in
    /// `other`: the candidate says (almost) nothing the other does not. A
    /// longer reply that quotes a shorter message is not contained in it.
    static func isContained(_ candidate: Set<Int>, in other: Set<Int>, threshold: Double) -> Bool {
        // Very short texts (a subject line) are left alone.
        guard candidate.count >= 4 else { return false }
        let shared = candidate.reduce(0) { $0 + (other.contains($1) ? 1 : 0) }
        return Double(shared) / Double(candidate.count) >= threshold
    }
}

private struct LexicalOnlySearchError: Error {}

private struct Candidate: Sendable {
    let chunk: StoredChunk
    let document: StoredDocument
    let source: StoredSource
    /// First-seen order, the last tie-breaker.
    let order: Int
    var score: Double = 0
    var signals = RetrievalSignals.none
}

/// Reciprocal rank fusion over any number of ranked lists.
private struct Fusion {
    let rankConstant: Double
    private var candidates = [UUID: Candidate]()

    init(rankConstant: Double) {
        self.rankConstant = rankConstant
    }

    var chunkIDs: [UUID] { Array(candidates.keys) }

    /// Best first. Ties go to keyword matches, then the higher raw keyword
    /// score, then the higher cosine, then the earlier chunk.
    var ranked: [Candidate] {
        candidates.values.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let lhsLexical = lhs.signals.lexicalScore ?? -1
            let rhsLexical = rhs.signals.lexicalScore ?? -1
            if lhsLexical != rhsLexical { return lhsLexical > rhsLexical }
            let lhsCosine = lhs.signals.cosineSimilarity ?? -2
            let rhsCosine = rhs.signals.cosineSimilarity ?? -2
            if lhsCosine != rhsCosine { return lhsCosine > rhsCosine }
            if lhs.chunk.startOffset != rhs.chunk.startOffset { return lhs.chunk.startOffset < rhs.chunk.startOffset }
            return lhs.order < rhs.order
        }
    }

    /// Adds `chunk` at `rank` (zero-based) of one list.
    mutating func add(
        _ chunk: StoredChunk,
        rank: Int,
        weight: Double,
        database: NotchBrainDatabase,
        signals update: (inout RetrievalSignals) -> Void
    ) async throws {
        let contribution = weight / (rankConstant + Double(rank + 1))
        if var existing = candidates[chunk.id] {
            existing.score += contribution
            update(&existing.signals)
            candidates[chunk.id] = existing
            return
        }
        guard let document = try await database.document(id: chunk.documentID),
              let source = try await database.source(id: chunk.sourceID) else { return }
        var candidate = Candidate(chunk: chunk, document: document, source: source, order: candidates.count)
        candidate.score = contribution
        update(&candidate.signals)
        candidates[chunk.id] = candidate
    }
}

private extension String {
    var normalizedRetrievalQuery: String {
        split { !$0.isLetter && !$0.isNumber }.map(String.init).joined(separator: " ")
    }
}
