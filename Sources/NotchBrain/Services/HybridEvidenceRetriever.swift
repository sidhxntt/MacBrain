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
///
/// Candidate generation is federated by connector kind
/// (`RetrievalConfiguration.federatedRetrievalEnabled`): beside the global
/// keyword and vector lists, each kind in scope gets its own vector list and
/// each small kind its own keyword list, fused as further lists. Over a
/// large index the global lists hold only long mail and folder chunks, while
/// the note or reminder a question is about ranks first within its own kind.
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
        // Meaning-based search starts at once: the question's embedding is a
        // round trip to the model, and while it is in flight (and while the
        // vector pass scores) the keyword lists below read the database.
        async let semanticSearch = semanticSearch(question: query, limit: candidateLimit, sourceIDs: sourceIDs)
        let federation = await federationScope(in: sourceIDs)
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
        // Each small kind's own keyword list, ranked in one pass over the
        // permitted chunks of those kinds alone. The lists only add
        // candidates: if they cannot be read, the global lists stand.
        let lexicalByKind = federation.keywordKinds.isEmpty ? [:] : (try? await database.searchLexicalChunks(
            matching: normalized,
            limit: candidateLimit,
            groups: federation.keywordKinds
        )) ?? [:]
        let semanticSearchResult = await semanticSearch

        var fusion = Fusion(rankConstant: configuration.fusionRankConstant)
        add(lexical, weight: 1, to: &fusion)
        add(focus, weight: Self.focusListWeight, to: &fusion, recordsSignals: false)
        // A kind's own list counts only when it holds a chunk the global
        // list missed. When the global list already holds all of it (always
        // so on a small index), adding it again would only move weight
        // between keyword and meaning.
        let lexicalIDs = Set(lexical.map(\.chunk.id))
        for kind in lexicalByKind.keys.sorted() {
            guard let matches = lexicalByKind[kind], matches.contains(where: { !lexicalIDs.contains($0.chunk.id) }) else { continue }
            add(matches, weight: 1, to: &fusion)
        }
        // Nearest neighbours always exist; the plainly unrelated ones are
        // not candidates.
        let semantic = semanticCandidates(semanticSearchResult.matches)
        add(semantic, to: &fusion)
        let semanticIDs = Set(semantic.map(\.chunk.id))
        for kind in semanticSearchResult.groupMatches.keys.sorted() {
            let matches = semanticCandidates(semanticSearchResult.groupMatches[kind] ?? [])
            guard matches.contains(where: { !semanticIDs.contains($0.chunk.id) }) else { continue }
            add(matches, to: &fusion)
        }
        if configuration.graphExpansionEnabled {
            let graph = try await database.graphRelatedChunks(
                to: fusion.chunkIDs,
                limit: min(4, candidateLimit),
                sourceIDs: sourceIDs
            )
            for (rank, chunk) in graph.enumerated() {
                fusion.add(chunk, rank: rank, weight: Self.graphListWeight) { _ in }
            }
        }

        var result = try await makeResult(from: fusion, limit: limit, documentsFirst: configuration.federatedRetrievalEnabled)
        result.semanticSearch = semanticSearchResult.summary
        result.topCosine = semanticSearchResult.matches.first.map { Double($0.cosineSimilarity) }
        // A source over the vector memory cap is a configured state, not
        // "not indexed yet"; only a failed search or sources still loading are.
        result.semanticCoverageIncomplete = semanticSearchResult.failed || !semanticSearchResult.pendingSourceIDs.isEmpty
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
        add(lexical, weight: 1, to: &fusion)
        add(focus, weight: Self.focusListWeight, to: &fusion, recordsSignals: false)
        var result = try await makeResult(from: fusion, limit: limit)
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
        var candidates = [(candidate: Candidate, document: StoredDocument, source: StoredSource)]()
        for chunk in try await database.chunks(ids: requested) where sourceIDs.contains(chunk.sourceID) {
            guard let document = try await database.document(id: chunk.documentID), !document.isDeleted,
                  let source = try await database.source(id: chunk.sourceID) else { continue }
            candidates.append((Candidate(chunk: chunk, order: candidates.count), document, source))
        }
        return EvidenceSearchResult(
            evidence: candidates.enumerated().map { index, item in
                makeEvidence(item.candidate, document: item.document, source: item.source, citationID: "S\(index + 1)")
            },
            isLowConfidence: false,
            rankedCandidates: candidates.map { traceItem($0.candidate, documentTitle: $0.document.title, source: $0.source) }
        )
    }

    /// The meaning-based search, or a failed one when there is no provider
    /// or the question cannot be embedded. It runs beside the keyword work
    /// of `search`, off this actor. Each kind's own nearest chunks come from
    /// the same pass; the kinds are read while the question is embedded
    /// (the keyword side reads them too, and one of the two reads is
    /// normally answered from the database's cache).
    private nonisolated func semanticSearch(question: String, limit: Int, sourceIDs: Set<UUID>?) async -> VectorSearchResult {
        guard let provider else { return VectorSearchResult(failed: true) }
        // The question is embedded as typed (the punctuation-free form is
        // for keyword search) with the model's query prefix, and compared
        // only with vectors stored under the matching index identifier.
        async let embedded = EmbeddingQuery.prepare(question: question, embeddingModel: embeddingModel, using: provider)
        let federation = await federationScope(in: sourceIDs)
        do {
            return try await database.nearestChunkMatches(
                to: embedded,
                limit: limit,
                sourceIDs: sourceIDs,
                groups: federation.kindOfSource,
                groupLimit: federation.kindOfSource.isEmpty ? 0 : limit
            )
        } catch {
            return VectorSearchResult(failed: true)
        }
    }

    /// The connector kinds of the sources in scope, when there is more than
    /// one kind with indexed chunks: every source's kind, for the vector
    /// lists, and the sources of each kind small enough for its own keyword
    /// list (`RetrievalConfiguration.federatedKeywordKindShare`). Kinds get
    /// keyword lists smallest first, and only while their chunks together
    /// stay within `federatedKeywordTotalShare` of the scope: the keyword
    /// pass scores every match of those kinds, so however the index is
    /// split it costs a fraction of the global search. Sizes are only a
    /// cost and weight heuristic; the scope is applied by the searches
    /// themselves.
    nonisolated func federationScope(in sourceIDs: Set<UUID>?) async -> Federation {
        // Sizes that cannot be read leave the search as it was, unfederated.
        guard configuration.federatedRetrievalEnabled,
              let sizes = try? await database.sourceSizes().filter({ sourceIDs?.contains($0.key) ?? true })
        else { return Federation() }
        var sourcesByKind: [String: Set<UUID>] = [:]
        var chunksByKind: [String: Int] = [:]
        for (sourceID, size) in sizes where size.chunkCount > 0 {
            sourcesByKind[size.kind, default: []].insert(sourceID)
            chunksByKind[size.kind, default: 0] += size.chunkCount
        }
        guard sourcesByKind.count > 1 else { return Federation() }
        let total = Double(chunksByKind.values.reduce(0, +))
        var federation = Federation()
        for (kind, sources) in sourcesByKind {
            for sourceID in sources { federation.kindOfSource[sourceID] = kind }
        }
        var keywordChunks = 0
        for (kind, count) in chunksByKind.sorted(by: { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }) {
            // Sorted smallest first, so no later kind fits either.
            guard Double(count) <= configuration.federatedKeywordKindShare * total,
                  Double(keywordChunks + count) <= configuration.federatedKeywordTotalShare * total
            else { break }
            keywordChunks += count
            federation.keywordKinds[kind] = sourcesByKind[kind]
        }
        return federation
    }

    private func semanticCandidates(_ matches: [VectorChunkMatch]) -> [VectorChunkMatch] {
        matches.filter { Double($0.cosineSimilarity) >= configuration.semanticCandidateFloor }
    }

    /// Adds one vector list, best first; equal cosines share a rank.
    private func add(_ matches: [VectorChunkMatch], to fusion: inout Fusion) {
        for (match, rank) in zip(matches, Self.sharedRanks(matches.map { Double($0.cosineSimilarity) })) {
            let cosine = Double(match.cosineSimilarity)
            fusion.add(match.chunk, rank: rank, weight: 1) {
                $0.cosineSimilarity = max($0.cosineSimilarity ?? -1, cosine)
            }
        }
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
    ) {
        for (match, rank) in zip(matches, Self.sharedRanks(matches.map(\.bm25))) {
            fusion.add(match.chunk, rank: rank, weight: weight) { signals in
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

    /// The evidence of the best fused candidates, under the per-document
    /// cap, the character budget and the near-duplicate rule.
    ///
    /// - Parameter documentsFirst: Take one chunk per document first and
    ///   let second chunks fill only the slots left, so that federated lists
    ///   that bring in more documents are not displaced by a document's
    ///   second chunk. The keyword stage, whose evidence the relevance gate
    ///   reads, keeps the plain fused order.
    ///
    /// Documents are read here, not while the lists are fused: the titles
    /// of every candidate for the trace in one read, and whole documents
    /// only for the chunks chosen as evidence.
    private func makeResult(from fusion: Fusion, limit: Int, documentsFirst: Bool = false) async throws -> EvidenceSearchResult {
        let fused = fusion.ranked
        let titles = try await database.documentTitles(ids: Array(Set(fused.map(\.chunk.documentID))))
        var sources = [UUID: StoredSource]()
        for sourceID in Set(fused.map(\.chunk.sourceID)) {
            sources[sourceID] = try await database.source(id: sourceID)
        }
        // A chunk whose document or source is gone is no candidate.
        let ranked = fused.filter { titles[$0.chunk.documentID] != nil && sources[$0.chunk.sourceID] != nil }
        var selected = [(rank: Int, candidate: Candidate)]()
        var represented = [(documentID: UUID, shingles: Set<Int>)]()
        func consider(_ candidate: Candidate, rank: Int, perDocument: Int) {
            // The cap is per document, not per connected source: one
            // mailbox or notes account may fill every slot, one long
            // document may not.
            guard selected.filter({ $0.candidate.chunk.documentID == candidate.chunk.documentID }).count < perDocument else { return }
            guard !selected.contains(where: { $0.candidate.chunk.documentID == candidate.chunk.documentID && abs($0.candidate.chunk.startOffset - candidate.chunk.startOffset) < 160 }) else { return }
            // Chunks are passed whole. One that does not fit the budget
            // left is skipped in favour of a lower-ranked one that does.
            let currentCharacters = selected.reduce(0) { $0 + excerpt(of: $1.candidate.chunk).count }
            guard currentCharacters + excerpt(of: candidate.chunk).count <= configuration.contextCharacterBudget else { return }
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
            guard !isDuplicate else { return }
            selected.append((rank, candidate))
        }
        // One chunk per document first, so a document's second chunk never
        // takes the slot of another document; second chunks then fill what
        // is left, and the result keeps the fused order.
        let cap = configuration.maximumEvidencePerDocument
        for perDocument in (documentsFirst ? Set([min(1, cap), cap]) : [cap]).sorted() {
            for (rank, candidate) in ranked.enumerated() where selected.count < limit {
                guard !selected.contains(where: { $0.rank == rank }) else { continue }
                consider(candidate, rank: rank, perDocument: perDocument)
            }
        }
        let documents = try await database.storedDocuments(ids: selected.map(\.candidate.chunk.documentID))
        let chosen = selected.sorted { $0.rank < $1.rank }.map(\.candidate).filter {
            documents[$0.chunk.documentID] != nil
        }

        let evidence = chosen.enumerated().compactMap { index, candidate -> RetrievalEvidence? in
            guard let document = documents[candidate.chunk.documentID], let source = sources[candidate.chunk.sourceID] else { return nil }
            return makeEvidence(candidate, document: document, source: source, citationID: "S\(index + 1)")
        }
        // Confidence comes from the raw scores, never from fused rank: the
        // first candidate is always ranked first.
        let isConfident = chosen.contains { candidate in
            let signals = candidate.signals
            return signals.matchedAllTerms
                || (signals.lexicalCoverage ?? 0) >= configuration.confidentLexicalCoverage
                || (signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity
        }
        return EvidenceSearchResult(
            evidence: evidence,
            isLowConfidence: evidence.isEmpty || !isConfident,
            rankedCandidates: ranked.compactMap { candidate in
                guard let title = titles[candidate.chunk.documentID], let source = sources[candidate.chunk.sourceID] else { return nil }
                return traceItem(candidate, documentTitle: title, source: source)
            }
        )
    }

    /// The chunk's whole text. Only a chunk longer than the entire budget is
    /// cut, to the budget.
    private func excerpt(of chunk: StoredChunk) -> Substring {
        chunk.text.prefix(max(1, configuration.contextCharacterBudget))
    }

    private func makeEvidence(_ candidate: Candidate, document: StoredDocument, source: StoredSource, citationID: String) -> RetrievalEvidence {
        let excerpt = excerpt(of: candidate.chunk)
        let location = CitationSourceLocation.resolve(
            sourceType: source.kind,
            externalID: document.externalID,
            metadata: document.metadata
        )
        return RetrievalEvidence(
            citationID: citationID, chunkID: candidate.chunk.id,
            sourceTitle: document.title, sourceType: source.kind,
            sourcePath: location.reference,
            sourceDate: document.modifiedAt ?? document.createdAt,
            excerpt: excerpt.trimmingCharacters(in: .whitespacesAndNewlines),
            startOffset: candidate.chunk.startOffset,
            endOffset: candidate.chunk.startOffset + excerpt.utf16.count,
            pageNumber: candidate.chunk.pageNumber,
            score: candidate.score,
            sourceURL: location.url,
            metadata: document.metadata,
            signals: candidate.signals
        )
    }

    private func traceItem(_ candidate: Candidate, documentTitle: String, source: StoredSource) -> RetrievalTraceItem {
        RetrievalTraceItem(
            chunkID: candidate.chunk.id,
            documentID: candidate.chunk.documentID,
            sourceID: source.id,
            connectorKind: source.kind,
            documentTitle: documentTitle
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

/// How one search is federated by connector kind; empty when it is not.
struct Federation: Equatable, Sendable {
    /// The kind of every source in scope that has chunks.
    var kindOfSource: [UUID: String] = [:]
    /// The sources of each kind that gets its own keyword list.
    var keywordKinds: [String: Set<UUID>] = [:]
}

/// A fused chunk. Its document and source are read once fusion is done
/// (`HybridEvidenceRetriever.makeResult`).
private struct Candidate: Sendable {
    let chunk: StoredChunk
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
        signals update: (inout RetrievalSignals) -> Void
    ) {
        let contribution = weight / (rankConstant + Double(rank + 1))
        if var existing = candidates[chunk.id] {
            existing.score += contribution
            update(&existing.signals)
            candidates[chunk.id] = existing
            return
        }
        var candidate = Candidate(chunk: chunk, order: candidates.count)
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
