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
        // What the vector pass needs from the database is read first and
        // handed to it, so that once the question is embedded it scores
        // beside the keyword lists instead of queueing behind them.
        let (prefetched, prefetch) = AsyncStream.makeStream(of: SemanticPrefetch.self, bufferingPolicy: .bufferingNewest(1))
        async let semanticSearch = semanticSearch(question: query, limit: candidateLimit, sourceIDs: sourceIDs, prefetched: prefetched)
        let federation = await federationScope(in: sourceIDs)
        prefetch.yield(SemanticPrefetch(
            federation: federation,
            revisions: provider == nil ? nil : try? await database.embeddingRevisionsByIdentifier()
        ))
        prefetch.finish()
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
    /// the same pass. The kinds and the vector change counters come from
    /// `search` (`prefetched`), read while the question is embedded; the
    /// pass then needs the database only to check its hits.
    private nonisolated func semanticSearch(
        question: String,
        limit: Int,
        sourceIDs: Set<UUID>?,
        prefetched: AsyncStream<SemanticPrefetch>
    ) async -> VectorSearchResult {
        guard let provider else { return VectorSearchResult(failed: true) }
        // The question is embedded as typed (the punctuation-free form is
        // for keyword search) with the model's query prefix, and compared
        // only with vectors stored under the matching index identifier.
        async let embedded = EmbeddingQuery.prepare(question: question, embeddingModel: embeddingModel, using: provider)
        var iterator = prefetched.makeAsyncIterator()
        let prefetch = await iterator.next() ?? SemanticPrefetch()
        let groups = prefetch.federation.kindOfSource
        do {
            let query = try await embedded
            if let revisions = prefetch.revisions {
                return try await database.nearestChunkMatches(
                    to: query,
                    revisions: revisions,
                    limit: limit,
                    sourceIDs: sourceIDs,
                    groups: groups,
                    groupLimit: groups.isEmpty ? 0 : limit
                )
            }
            return try await database.nearestChunkMatches(
                to: query,
                limit: limit,
                sourceIDs: sourceIDs,
                groups: groups,
                groupLimit: groups.isEmpty ? 0 : limit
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
    /// cap, the character budget, the near-duplicate rule and the bulk
    /// share (`select`), each document led by its strongest chunk and each
    /// recurring bulk mail cut to its share (`collapsingRecurringDocuments`).
    ///
    /// - Parameter documentsFirst: Offer one chunk per document first and
    ///   let second chunks fill only the slots left, so that federated lists
    ///   that bring in more documents are not displaced by a document's
    ///   second chunk. The result keeps the fused order. The keyword stage,
    ///   whose evidence the relevance gate reads, does not use it.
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
        let ranked = fused.compactMap { candidate -> Candidate? in
            guard titles[candidate.chunk.documentID] != nil, let source = sources[candidate.chunk.sourceID] else { return nil }
            var candidate = candidate
            candidate.sourceKind = source.kind
            return candidate
        }
        // Titles, senders and dates of bulk documents only, without their
        // text, for the recurring-mail collapse.
        let headers = configuration.maximumEvidencePerRecurringTitle > 0
            ? try await database.documentHeaders(ids: ranked.filter { isBulk($0) }.map(\.chunk.documentID))
            : [:]
        let leading = Self.collapsingRecurringDocuments(
            Self.leadingWithStrongestChunk(ranked, configuration: configuration),
            headers: headers,
            configuration: configuration
        )
        var picked = select(from: documentsFirst ? Self.documentsFirst(leading) : leading, limit: limit)
        if documentsFirst {
            let place = Dictionary(leading.enumerated().map { ($1.chunk.id, $0) }, uniquingKeysWith: min)
            picked.sort { place[$0.chunk.id, default: .max] < place[$1.chunk.id, default: .max] }
        }
        let documents = try await database.storedDocuments(ids: picked.map(\.chunk.documentID))
        let selected = picked.filter { documents[$0.chunk.documentID] != nil }

        let evidence = selected.enumerated().compactMap { index, candidate -> RetrievalEvidence? in
            guard let document = documents[candidate.chunk.documentID], let source = sources[candidate.chunk.sourceID] else { return nil }
            return makeEvidence(candidate, document: document, source: source, citationID: "S\(index + 1)")
        }
        return EvidenceSearchResult(
            evidence: evidence,
            isLowConfidence: evidence.isEmpty || !selected.contains(where: isConfident),
            rankedCandidates: ranked.compactMap { candidate in
                guard let title = titles[candidate.chunk.documentID], let source = sources[candidate.chunk.sourceID] else { return nil }
                return traceItem(candidate, documentTitle: title, source: source)
            }
        )
    }

    /// Up to `limit` of `ordered`, kept in their order.
    ///
    /// The cap is per document, not per connected source: one mailbox or
    /// notes account may fill every slot, one long document may not. Chunks
    /// are passed whole; one that does not fit the budget left is skipped in
    /// favour of a lower-ranked one that does.
    ///
    /// Bulk chunks (`RetrievalConfiguration.bulkSourceKinds`) keep
    /// `bulkEvidenceShare` of the slots while competitive chunks of other
    /// kinds are waiting further down: in a large index thousands of long
    /// mails and files outrank the one note that answers, and the model
    /// cites whatever comes first. The next bulk chunk waits as long as
    /// taking it would leave too few slots for them. Once one waits, only
    /// competitive chunks pass it: a later mail, or a chunk of another kind
    /// that does not match the question in its own right, waits behind it,
    /// so a held slot never goes to a chunk that ranks lower and matches no
    /// better. Slots the competitive chunks cannot take (budget, duplicates,
    /// per-document cap) go to the waiting chunks in fused order, so they
    /// end up where taking every chunk in order would have put them. With
    /// nothing competitive waiting, nothing is held back.
    ///
    /// A bulk chunk that would be the selection's only confident one is
    /// never held back, not even behind a bulk chunk already waiting: the
    /// slot it gives up may go to a chunk that is competitive but not
    /// confident, and the evidence must not turn low confidence because a
    /// share was kept.
    private func select(from ordered: [Candidate], limit: Int) -> [Candidate] {
        guard limit > 0 else { return [] }
        let bulkShare = max(1, Int((Double(limit) * configuration.bulkEvidenceShare).rounded(.up)))
        let competitive = ordered.indices.filter { !isBulk(ordered[$0]) && isCompetitive(ordered[$0]) }
        var selected = [(position: Int, candidate: Candidate)]()
        // Every chunk later ones are compared with for near duplicates:
        // chosen, dropped as a copy, or waiting.
        var represented = [(documentID: UUID, shingles: Set<Int>)]()
        var characters = 0
        var waiting = [Int]()

        func fits(_ candidate: Candidate) -> Bool {
            let sameDocument = selected.filter { $0.candidate.chunk.documentID == candidate.chunk.documentID }
            guard sameDocument.count < configuration.maximumEvidencePerDocument,
                  !sameDocument.contains(where: { abs($0.candidate.chunk.startOffset - candidate.chunk.startOffset) < 160 })
            else { return false }
            return characters + excerpt(of: candidate.chunk).count <= configuration.contextCharacterBudget
        }
        // A quoted mail thread repeats the message it answers: the copy in
        // another document gives its slot to something new. A copy of a copy
        // is a copy too: dropped duplicates stay on the list the next
        // candidates are compared with, and so do waiting chunks, which
        // still rank where they rank. Whichever copy ranks first: a reply
        // that quotes a chosen message is a copy too when the quote is most
        // of it.
        func isDuplicate(_ candidate: Candidate, shingles own: Set<Int>) -> Bool {
            represented.contains { other in
                other.documentID != candidate.chunk.documentID
                    && (Self.isContained(own, in: other.shingles, threshold: configuration.nearDuplicateContainment)
                        || Self.quotesMostly(own, other.shingles, threshold: configuration.nearDuplicateContainment))
            }
        }
        // Competitive chunks after `position` that could still be taken.
        func competitiveWaiting(after position: Int) -> Int {
            var perDocument = [UUID: Int]()
            for item in selected { perDocument[item.candidate.chunk.documentID, default: 0] += 1 }
            var count = 0
            for index in competitive where index > position {
                let documentID = ordered[index].chunk.documentID
                guard perDocument[documentID, default: 0] < configuration.maximumEvidencePerDocument else { continue }
                perDocument[documentID, default: 0] += 1
                count += 1
            }
            return count
        }
        // Whether the chunk at `position` waits for the competitive chunks
        // further down instead of taking a slot now. Only a competitive
        // chunk passes one that waits.
        func waits(_ position: Int) -> Bool {
            let candidate = ordered[position]
            let isBulk = isBulk(candidate)
            if !isBulk, isCompetitive(candidate) { return false }
            // Checked before a waiting chunk holds everything behind it: a
            // confident bulk chunk queued behind a held one would otherwise
            // wait too, and the slots go to competitive chunks none of which
            // is confident.
            if isBulk, isConfident(candidate), !selected.contains(where: { isConfident($0.candidate) }) {
                return false
            }
            if !waiting.isEmpty { return true }
            guard isBulk, selected.count(where: { self.isBulk($0.candidate) }) >= bulkShare else { return false }
            return selected.count + 1 + competitiveWaiting(after: position) > limit
        }
        func take(_ position: Int) {
            let candidate = ordered[position]
            selected.append((position, candidate))
            characters += excerpt(of: candidate.chunk).count
        }

        for (position, candidate) in ordered.enumerated() where selected.count < limit {
            guard fits(candidate) else { continue }
            let own = Self.shingles(of: candidate.chunk.text)
            let duplicate = isDuplicate(candidate, shingles: own)
            represented.append((candidate.chunk.documentID, own))
            if duplicate { continue }
            if waits(position) {
                waiting.append(position)
                continue
            }
            take(position)
        }
        // Waiting chunks are in fused order and were no copy of anything
        // ranked above them; whatever ranks below and copies them was
        // dropped.
        for position in waiting where selected.count < limit {
            guard fits(ordered[position]) else { continue }
            take(position)
        }
        return selected.sorted { $0.position < $1.position }.map(\.candidate)
    }

    private func isBulk(_ candidate: Candidate) -> Bool {
        configuration.bulkSourceKinds.contains(candidate.sourceKind)
    }

    /// The evidence is not low confidence when a selected chunk matched
    /// every keyword, a confident share of them, or a confident cosine.
    /// Raw scores only, never fused rank: the first candidate is always
    /// ranked first.
    private func isConfident(_ candidate: Candidate) -> Bool {
        let signals = candidate.signals
        return signals.matchedAllTerms
            || (signals.lexicalCoverage ?? 0) >= configuration.confidentLexicalCoverage
            || (signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity
    }

    /// The candidate matches the question in its own right, on a raw score
    /// rather than its fused rank: every keyword, most of them, or a cosine
    /// at which meaning alone may answer (`semanticAcceptanceThreshold`).
    private func isCompetitive(_ candidate: Candidate) -> Bool {
        let signals = candidate.signals
        return signals.matchedAllTerms
            || (signals.lexicalCoverage ?? 0) >= configuration.confidentLexicalCoverage
            || (signals.cosineSimilarity ?? -1) >= configuration.semanticAcceptanceThreshold
    }

    /// `ranked` with each document's chunks reassigned to the places its
    /// chunks hold, strongest raw match first. A document keeps the places
    /// fusion gave it; only which of its chunks fills the first one changes.
    ///
    /// Fused rank adds lists up: a chunk that sits weakly in both (one rare
    /// keyword, a middling cosine) outranks, in its own document, the chunk
    /// only meaning found but found closest, and often only the document's
    /// first place is inside the slots.
    /// Strength: every keyword matched, then a confident keyword coverage
    /// or cosine (`confidentLexicalCoverage`, `confidentSemanticSimilarity`),
    /// then neither. Among confident chunks the higher coverage, then the
    /// higher cosine leads; otherwise fused order stands. Coverage is
    /// compared first on purpose: a chunk holding most of the question's
    /// own words (coverage 0.6, cosine 0.3) leads one only close in meaning
    /// (coverage 0, cosine 0.9), since the words name what was asked and
    /// a cosine only says the topic is near.
    private static func leadingWithStrongestChunk(
        _ ranked: [Candidate],
        configuration: RetrievalConfiguration
    ) -> [Candidate] {
        func strength(_ signals: RetrievalSignals) -> Int {
            matchStrength(signals, configuration: configuration)
        }
        var positions = [UUID: [Int]]()
        for (position, candidate) in ranked.enumerated() {
            positions[candidate.chunk.documentID, default: []].append(position)
        }
        var result = ranked
        for places in positions.values where places.count > 1 {
            let strongestFirst = places.sorted { lhs, rhs in
                let left = ranked[lhs].signals
                let right = ranked[rhs].signals
                let leftStrength = strength(left)
                let rightStrength = strength(right)
                if leftStrength != rightStrength { return leftStrength > rightStrength }
                if leftStrength > 0 {
                    let leftCoverage = left.lexicalCoverage ?? 0
                    let rightCoverage = right.lexicalCoverage ?? 0
                    if leftCoverage != rightCoverage { return leftCoverage > rightCoverage }
                    let leftCosine = left.cosineSimilarity ?? -1
                    let rightCosine = right.cosineSimilarity ?? -1
                    if leftCosine != rightCosine { return leftCosine > rightCosine }
                }
                return lhs < rhs
            }
            for (place, source) in zip(places, strongestFirst) {
                result[place] = ranked[source]
            }
        }
        return result
    }

    /// `ordered` with each document's first chunk in order, then every
    /// further chunk in order: `select` offers a document's second chunk a
    /// slot only once every document had the chance of one.
    private static func documentsFirst(_ ordered: [Candidate]) -> [Candidate] {
        var seen = Set<UUID>()
        var firsts = [Candidate]()
        var rest = [Candidate]()
        for candidate in ordered {
            if seen.insert(candidate.chunk.documentID).inserted {
                firsts.append(candidate)
            } else {
                rest.append(candidate)
            }
        }
        return firsts + rest
    }

    /// Every keyword matched (2), a confident keyword coverage or cosine
    /// (1), or neither (0).
    private static func matchStrength(_ signals: RetrievalSignals, configuration: RetrievalConfiguration) -> Int {
        if signals.matchedAllTerms { return 2 }
        if (signals.lexicalCoverage ?? 0) >= configuration.confidentLexicalCoverage
            || (signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity {
            return 1
        }
        return 0
    }

    /// `ordered` with each recurring bulk document cut to
    /// `maximumEvidencePerRecurringTitle` slots.
    ///
    /// A mail sent again and again under one subject by one sender (a
    /// weekly digest, a shipping notice) can fill every slot in a large
    /// mailbox: its copies match the question's words in the subject and
    /// sit equally close in meaning, while only one or two of them hold
    /// the fact asked for. Documents of a bulk kind with the same
    /// normalised title and sender form one group. The group keeps its
    /// first fused places, filled with its strongest raw matches, one chunk
    /// per document, and gives up the rest, so the slots go to other
    /// documents. The kept copies fill those places newest first: when an
    /// older copy gives a different value, the current one is read first
    /// (scale diagnosis 3, RC2).
    ///
    /// Strongest: the higher `matchStrength`, then the higher keyword
    /// coverage, then the higher cosine to two decimals (copies of one mail
    /// differ further down only by noise), then the newest document, then
    /// fused order. Documents of other kinds, without a sender or a title,
    /// or under a title of their own are left as they are, and so is a
    /// group of one document, which the per-document cap already bounds.
    /// A limit of 0 or less turns this off.
    ///
    /// - Parameter headers: The candidates' documents without their text,
    ///   by ID; a candidate whose document is missing is left as it is.
    private static func collapsingRecurringDocuments(
        _ ordered: [Candidate],
        headers: [UUID: StoredDocument],
        configuration: RetrievalConfiguration
    ) -> [Candidate] {
        let keep = configuration.maximumEvidencePerRecurringTitle
        guard keep > 0 else { return ordered }
        var groups = [String: [Int]]()
        for (position, candidate) in ordered.enumerated() {
            guard let key = recurrenceKey(of: candidate, header: headers[candidate.chunk.documentID], configuration: configuration)
            else { continue }
            groups[key, default: []].append(position)
        }
        func isStronger(_ lhs: Int, than rhs: Int) -> Bool {
            let left = ordered[lhs]
            let right = ordered[rhs]
            let leftStrength = matchStrength(left.signals, configuration: configuration)
            let rightStrength = matchStrength(right.signals, configuration: configuration)
            if leftStrength != rightStrength { return leftStrength > rightStrength }
            let leftCoverage = left.signals.lexicalCoverage ?? 0
            let rightCoverage = right.signals.lexicalCoverage ?? 0
            if leftCoverage != rightCoverage { return leftCoverage > rightCoverage }
            let leftCosine = ((left.signals.cosineSimilarity ?? -1) * 100).rounded()
            let rightCosine = ((right.signals.cosineSimilarity ?? -1) * 100).rounded()
            if leftCosine != rightCosine { return leftCosine > rightCosine }
            let leftDate = date(of: lhs)
            let rightDate = date(of: rhs)
            if leftDate != rightDate { return leftDate > rightDate }
            return lhs < rhs
        }
        func date(of place: Int) -> Date {
            let header = headers[ordered[place].chunk.documentID]
            return header?.modifiedAt ?? header?.createdAt ?? .distantPast
        }
        var replacement = [Int: Candidate]()
        var removed = Set<Int>()
        for places in groups.values {
            var bestOfDocument = [UUID: Int]()
            for place in places {
                let documentID = ordered[place].chunk.documentID
                if let best = bestOfDocument[documentID], !isStronger(place, than: best) { continue }
                bestOfDocument[documentID] = place
            }
            guard bestOfDocument.count > 1 else { continue }
            // The strongest copies are kept and shown newest first: when
            // they give different values, the current one leads.
            let strongest = Array(bestOfDocument.values.sorted(by: isStronger).prefix(keep))
            let kept = strongest.indices.sorted { lhs, rhs in
                let leftDate = date(of: strongest[lhs])
                let rightDate = date(of: strongest[rhs])
                return leftDate != rightDate ? leftDate > rightDate : lhs < rhs
            }.map { strongest[$0] }
            for (index, place) in places.enumerated() {
                if index < kept.count {
                    replacement[place] = ordered[kept[index]]
                } else {
                    removed.insert(place)
                }
            }
        }
        guard !removed.isEmpty || !replacement.isEmpty else { return ordered }
        return ordered.indices.compactMap { place in
            removed.contains(place) ? nil : replacement[place] ?? ordered[place]
        }
    }

    /// Kind, sender and title of a bulk document that may recur, or `nil`.
    private static func recurrenceKey(
        of candidate: Candidate,
        header: StoredDocument?,
        configuration: RetrievalConfiguration
    ) -> String? {
        guard configuration.bulkSourceKinds.contains(candidate.sourceKind),
              let header,
              let sender = header.metadata["sender"].map(normalizedRecurrenceText), !sender.isEmpty
        else { return nil }
        let title = normalizedRecurrenceText(header.title)
        guard !title.isEmpty else { return nil }
        return [candidate.sourceKind, sender, title].joined(separator: "\u{1F}")
    }

    /// Case, accents, width, punctuation and spacing folded: "Your  Weekly
    /// Digest!" and "your weekly digest" are one title. Digits stay, so
    /// "Invoice 1041" and "Invoice 1042" are two.
    static func normalizedRecurrenceText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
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

/// What `HybridEvidenceRetriever.search` reads for its vector pass before
/// the keyword lists: the federation, and the vector change counters of
/// every index identifier (`nil` when they could not be read, and the pass
/// reads them itself).
private struct SemanticPrefetch: Sendable {
    var federation = Federation()
    var revisions: [String: [UUID: EmbeddingRevision]]?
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
    /// `StoredSource.kind`, set once the sources are read.
    var sourceKind = ""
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
