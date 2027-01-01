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
///
/// Ranking by words and meaning cannot tell a mail the user wrote to a
/// company from the many it sent them. Records a question's wording points
/// at like that lead what fusion found (`LeadingRecordSearch`).
actor HybridEvidenceRetriever {
    private let database: MacBrainDatabase
    private let provider: (any InferenceProvider)?
    private let embeddingModel: String
    private let configuration: RetrievalConfiguration

    /// Weight of the list searched for a follow-up's own new words
    /// (`focusQuery`), so they are not outranked by the words of the question
    /// it continues.
    static let focusListWeight = 2.0
    /// Weight of graph-related chunks, when graph expansion is on.
    static let graphListWeight = 0.5
    /// Recurring bulk documents whose further copies one search reads
    /// (`probeRecurringInstances`), those ranked first.
    static let maximumProbedGroups = 2
    /// Records holding every word of the question that get a place even when
    /// fusion ranks them below the evidence (`givingPlaces`).
    static let maximumWholeMatches = 2

    init(database: MacBrainDatabase, provider: (any InferenceProvider)? = nil, embeddingModel: String = "", configuration: RetrievalConfiguration = .init()) {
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
        // A follow-up is searched with the questions it continues, whose
        // words can drown its own.
        let wording = LeadingRecordWording(query: query)
        let ownWords: [LexicalChunkMatch] = if configuration.federatedRetrievalEnabled, let own = wording.ownWordsToSearch {
            (try? await database.searchLexicalChunks(matching: own, limit: Self.ownWordMatchesRead, sourceIDs: sourceIDs)) ?? []
        } else {
            []
        }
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

        var result = try await makeResult(
            from: fusion,
            limit: limit,
            query: query,
            documentsFirst: configuration.federatedRetrievalEnabled,
            probeScope: ProbeScope(sourceIDs: sourceIDs),
            wording: wording,
            keywordLeader: lexical.first,
            ownWholeMatch: ownWords.first(where: \.matchedAllTerms)
        )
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
        var result = try await makeResult(from: fusion, limit: limit, query: query)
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

    /// Matches read to find the best one that holds every new word of a
    /// follow-up.
    private static let ownWordMatchesRead = 3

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
    /// - Parameters:
    ///   - query: The question searched for; the share of its words each
    ///     chunk holds (`rawCoverage`) decides which chunk of a document,
    ///     and which copy of a recurring mail, takes its place.
    ///   - documentsFirst: Offer one chunk per document first and let
    ///     second chunks fill only the slots left, so that federated lists
    ///     that bring in more documents are not displaced by a document's
    ///     second chunk; only the leading record may offer its second chunk
    ///     at once (`RetrievalConfiguration.leadingRecordChunks`), or, when
    ///     it is short, its whole text as one block in place of its chunks
    ///     (`wholeRecord`). The result keeps the fused order. The keyword
    ///     stage, whose evidence the relevance gate reads, does not use it.
    ///   - probeScope: Read further copies of a recurring bulk document
    ///     (`probeRecurringInstances`) within this scope; `nil` (the keyword
    ///     stage) reads none.
    ///   - wording: What the question says about the record it wants beyond
    ///     its words; `nil` (the keyword stage) reads no leading records.
    ///   - keywordLeader: The best keyword match.
    ///   - ownWholeMatch: The best match that holds every word of a
    ///     follow-up's own line. It gets a place behind the leaders: it is
    ///     often the record asked about, and when it is not, it must not
    ///     come before the records the conversation is about.
    ///
    /// Documents are read here, not while the lists are fused: the titles
    /// of every candidate for the trace in one read, and whole documents
    /// only for the chunks chosen as evidence.
    private func makeResult(
        from fusion: Fusion,
        limit: Int,
        query: String,
        documentsFirst: Bool = false,
        probeScope: ProbeScope? = nil,
        wording: LeadingRecordWording? = nil,
        keywordLeader: LexicalChunkMatch? = nil,
        ownWholeMatch: LexicalChunkMatch? = nil
    ) async throws -> EvidenceSearchResult {
        let fused = fusion.ranked
        var titles = try await database.documentTitles(ids: Array(Set(fused.map(\.chunk.documentID))))
        var sources = [UUID: StoredSource]()
        for sourceID in Set(fused.map(\.chunk.sourceID)) {
            sources[sourceID] = try await database.source(id: sourceID)
        }
        // A chunk whose document or source is gone is no candidate.
        var ranked = fused.compactMap { candidate -> Candidate? in
            guard titles[candidate.chunk.documentID] != nil, let source = sources[candidate.chunk.sourceID] else { return nil }
            var candidate = candidate
            candidate.sourceKind = source.kind
            return candidate
        }
        // Titles, senders, dates and metadata, without the text: of bulk
        // documents for the recurring-mail collapse, and of documents with
        // more than one candidate chunk, whose shared title and metadata
        // count toward each chunk's coverage alike.
        var chunksPerDocument = [UUID: Int]()
        for candidate in ranked { chunksPerDocument[candidate.chunk.documentID, default: 0] += 1 }
        let headerIDs = ranked.filter { candidate in
            (configuration.maximumEvidencePerRecurringTitle > 0 && isBulk(candidate))
                || chunksPerDocument[candidate.chunk.documentID, default: 0] > 1
        }.map(\.chunk.documentID)
        var headers = headerIDs.isEmpty ? [:] : try await database.documentHeaders(ids: headerIDs)
        let terms = EvidencePresentation.matchTerms(in: query)
        for index in ranked.indices {
            let documentID = ranked[index].chunk.documentID
            ranked[index].rawCoverage = Self.rawCoverage(
                of: terms,
                title: titles[documentID] ?? "",
                metadata: headers[documentID]?.metadata ?? [:],
                text: ranked[index].chunk.text
            )
        }
        if let wording {
            let leads = await leadingRecords(wording: wording, scope: probeScope?.sourceIDs, keywordLeader: keywordLeader)
            for record in leads.records {
                headers[record.header.id] = record.header
                titles[record.header.id] = record.header.title
            }
            var own = [Candidate]()
            if let ownWholeMatch, !ranked.contains(where: { $0.chunk.id == ownWholeMatch.chunk.id }),
               let header = try await database.documentHeaders(ids: [ownWholeMatch.chunk.documentID]).values.first, !header.isDeleted {
                headers[header.id] = header
                titles[header.id] = header.title
                own.append(candidate(for: ownWholeMatch, header: header, terms: terms, order: ranked.count))
            }
            for sourceID in Set(leads.records.map(\.match.chunk.sourceID) + own.map(\.chunk.sourceID)) where sources[sourceID] == nil {
                sources[sourceID] = try await database.source(id: sourceID)
            }
            ranked = leading(ranked, with: leads, terms: terms) + own
            ranked = ranked.compactMap { candidate in
                guard let source = sources[candidate.chunk.sourceID] else { return nil }
                var candidate = candidate
                candidate.sourceKind = source.kind
                return candidate
            }
        }
        let strongest = Self.leadingWithStrongestChunk(ranked, configuration: configuration)
        let probed = probeScope == nil ? [] : await probeRecurringInstances(
            among: strongest,
            headers: &headers,
            query: query,
            terms: terms,
            sourceIDs: probeScope?.sourceIDs
        )
        let leading = Self.collapsingRecurringDocuments(
            strongest,
            headers: headers,
            probed: probed,
            configuration: configuration
        )
        // A probed copy that took a place is a candidate of this search.
        let leadingIDs = Set(leading.map(\.chunk.id))
        let probedKept = probed.filter { leadingIDs.contains($0.chunk.id) }
        for candidate in probedKept {
            titles[candidate.chunk.documentID] = headers[candidate.chunk.documentID]?.title
        }
        ranked += probedKept
        let record = documentsFirst ? leadingRecord(in: leading) : nil
        var documents = [UUID: StoredDocument]()
        var wholePicked: [Candidate]?
        if let whole = try await wholeRecord(record, in: leading, documents: &documents) {
            // The record's chunks give way to its whole text, at the place
            // its strongest chunk holds; the slots they took go to other
            // documents.
            let offered = leading.compactMap { candidate -> Candidate? in
                guard candidate.chunk.documentID == whole.chunk.documentID else { return candidate }
                return candidate.chunk.id == whole.chunk.id ? whole : nil
            }
            let picked = select(from: Self.documentsFirst(offered), limit: limit)
            // When what ranks before it leaves too little of the budget,
            // the record offers its chunks, as a longer one does.
            if picked.contains(where: { $0.chunk.id == whole.chunk.id }) { wholePicked = picked }
        }
        var picked = wholePicked ?? select(
            from: documentsFirst
                ? Self.documentsFirst(
                    leading,
                    leadingRecord: offersFurtherChunks ? record : nil,
                    chunks: configuration.leadingRecordChunks
                )
                : leading,
            limit: limit
        )
        if wording != nil {
            let whole = leading
                .filter { !$0.isPointedAt && $0.signals.matchedAllTerms && ($0.signals.queryTermCount ?? 0) >= 2 }
                .sorted { ($0.signals.lexicalScore ?? 0) > ($1.signals.lexicalScore ?? 0) }
            picked = givingPlaces(to: Self.firstOfEachDocument(whole).prefix(Self.maximumWholeMatches), in: picked, limit: limit)
        }
        if documentsFirst {
            let place = Dictionary(leading.enumerated().map { ($1.chunk.id, $0) }, uniquingKeysWith: min)
            picked.sort { place[$0.chunk.id, default: .max] < place[$1.chunk.id, default: .max] }
        }
        if let ownWholeMatch, let own = leading.first(where: { $0.chunk.documentID == ownWholeMatch.chunk.documentID }) {
            picked = Self.behindTheLeaders(own.chunk.documentID, in: givingPlaces(to: [own], in: picked, limit: limit), limit: limit)
        }
        picked = leadingWithIdentified(picked, among: ranked, query: query, titles: titles, limit: limit)
        let unread = Set(picked.map(\.chunk.documentID)).subtracting(documents.keys)
        if !unread.isEmpty {
            documents.merge(try await database.storedDocuments(ids: Array(unread))) { read, _ in read }
        }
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

    // MARK: Records the question points at

    private struct Leads {
        var records = [LeadingRecord]()
        /// Read because visited pages lead (`LeadingRecordSearch.besidesPages`).
        var areBesidePages = false
    }

    private func leadingRecords(
        wording: LeadingRecordWording,
        scope: Set<UUID>?,
        keywordLeader: LexicalChunkMatch?
    ) async -> Leads {
        guard let sizes = try? await database.sourceSizes() else { return Leads() }
        let search = LeadingRecordSearch(
            database: database,
            wording: wording,
            kindOfSource: sizes.filter { scope?.contains($0.key) ?? true }.mapValues(\.kind)
        )
        var leads = Leads(records: await search.sentByUser())
        if leads.records.isEmpty {
            leads.records = await search.besidesPages(leading: keywordLeader)
            leads.areBesidePages = true
        }
        return leads
    }

    /// `ranked` behind the records the question points at.
    private func leading(
        _ ranked: [Candidate],
        with leads: Leads,
        terms: Set<String>
    ) -> [Candidate] {
        guard !leads.records.isEmpty else { return ranked }
        let documents = Set(leads.records.map(\.header.id))
        let front = leads.records.enumerated().map { index, record in
            let found = ranked.first { $0.chunk.id == record.match.chunk.id }
            var lead = candidate(
                for: record.match, header: record.header, terms: terms, metWords: record.metWords,
                order: found?.order ?? ranked.count + index, signals: found?.signals ?? .none
            )
            lead.score = ranked.first?.score ?? 0
            lead.isPointedAt = true
            lead.isBesidePages = leads.areBesidePages
            return lead
        }
        let frontIDs = Set(front.map(\.chunk.id))
        return front + ranked.compactMap { candidate in
            guard !frontIDs.contains(candidate.chunk.id) else { return nil }
            var candidate = candidate
            candidate.isPointedAt = documents.contains(candidate.chunk.documentID)
            return candidate
        }
    }

    /// A candidate no fused list ranked, with the share of the question's
    /// words it holds as its keyword coverage. `metWords` count as held.
    private func candidate(
        for match: LexicalChunkMatch,
        header: StoredDocument,
        terms: Set<String>,
        metWords: Set<String> = [],
        order: Int,
        signals: RetrievalSignals = .none
    ) -> Candidate {
        var candidate = Candidate(chunk: match.chunk, order: order)
        let rest = terms.subtracting(metWords)
        let held = Self.rawCoverage(of: rest, title: header.title, metadata: header.metadata, text: match.chunk.text) ?? 1
        let coverage = terms.isEmpty ? 0 : (Double(rest.count) * held + Double(terms.count - rest.count)) / Double(terms.count)
        candidate.rawCoverage = coverage
        candidate.signals = signals
        candidate.signals.lexicalScore = max(signals.lexicalScore ?? 0, match.bm25)
        candidate.signals.lexicalScorer = match.scorer
        candidate.signals.queryTermCount = terms.count
        candidate.signals.lexicalCoverage = max(signals.lexicalCoverage ?? 0, coverage)
        candidate.signals.matchedAllTerms = signals.matchedAllTerms || coverage == 1
        return candidate
    }

    private static func firstOfEachDocument(_ candidates: [Candidate]) -> [Candidate] {
        var seen = Set<UUID>()
        return candidates.filter { seen.insert($0.chunk.documentID).inserted }
    }

    /// `picked` with a place for each of `wanted` whose document has none,
    /// at the end. Fusion adds lists up, so chunks near in meaning that hold
    /// half of the question's words rank above the one that holds them all
    /// and is not near. The weakest picked chunk gives way: the last one that
    /// holds less than the whole question and is not pointed at. The first
    /// stays, and so does everything when no chunk can go.
    private func givingPlaces(
        to wanted: some Sequence<Candidate>,
        in picked: [Candidate],
        limit: Int
    ) -> [Candidate] {
        var result = picked
        let kept = Set(wanted.map(\.chunk.id))
        for candidate in wanted where !result.contains(where: { $0.chunk.documentID == candidate.chunk.documentID }) {
            guard !isCopy(candidate, of: result) else { continue }
            var next = result
            while next.count >= limit || !fits(next + [candidate]) {
                guard let weakest = next.lastIndex(where: { !$0.isPointedAt && !kept.contains($0.chunk.id) && $0.coverage < 1 }),
                      weakest > 0, next.count > result.count - 2 else { next = []; break }
                next.remove(at: weakest)
            }
            if !next.isEmpty { result = next + [candidate] }
        }
        return result
    }

    /// `picked` with `document` in the last place that a follow-up keeps:
    /// the places after it go to the chunks the previous answer cited
    /// (`EvidenceSearchResult.carryingOver`).
    private static func behindTheLeaders(_ document: UUID, in picked: [Candidate], limit: Int) -> [Candidate] {
        let last = max(1, limit - EvidenceSearchResult.maximumCarriedOverEvidence - 1)
        guard let place = picked.firstIndex(where: { $0.chunk.documentID == document }), place > last else { return picked }
        var result = picked
        result.insert(result.remove(at: place), at: last)
        return result
    }

    private func fits(_ candidates: [Candidate]) -> Bool {
        candidates.reduce(0) { $0 + excerpt(of: $1.chunk).count } <= configuration.contextCharacterBudget
    }

    private func isCopy(_ candidate: Candidate, of others: [Candidate]) -> Bool {
        let own = Self.shingles(of: candidate.chunk.text)
        return others.contains { Self.isContained(own, in: Self.shingles(of: $0.chunk.text), threshold: configuration.nearDuplicateContainment) }
    }

    // MARK: Selection

    /// `picked` with the best record of each identifier the question asks
    /// about in front: the user means that booking or order, whatever else
    /// is close in meaning. Its further records keep their place, so that
    /// six mails about one booking do not come before the record that
    /// answers ("the cab for the flight on booking QX7R2T").
    ///
    /// Fusion ranks a chunk that only holds the code below those found by
    /// both its words and its meaning. When no record of the code was
    /// picked, the best one of `ranked` takes the place of the last chunk
    /// picked. Nothing else is left out.
    private func leadingWithIdentified(
        _ picked: [Candidate],
        among ranked: [Candidate],
        query: String,
        titles: [UUID: String],
        limit: Int
    ) -> [Candidate] {
        guard !picked.isEmpty, let identifiers = DistinctiveIdentifiers(in: query) else { return picked }
        var first = [Candidate]()
        for value in identifiers.values {
            let isMeant = { (candidate: Candidate) in
                identifiers.means(value, by: [titles[candidate.chunk.documentID] ?? "", candidate.chunk.text])
            }
            guard let best = picked.first(where: isMeant) ?? ranked.first(where: isMeant) else { continue }
            // Another chunk of its record may have been picked.
            let place = picked.first { $0.chunk.documentID == best.chunk.documentID } ?? best
            if !first.contains(where: { $0.chunk.id == place.chunk.id }) { first.append(place) }
        }
        let leading = Set(first.map(\.chunk.id))
        var rest = picked.filter { !leading.contains($0.chunk.id) }
        guard first.count + rest.count > picked.count else { return first + rest }
        while !rest.isEmpty, first.count + rest.count > limit
            || (first + rest).reduce(0, { $0 + excerpt(of: $1.chunk).count }) > configuration.contextCharacterBudget {
            rest.removeLast()
        }
        return first + rest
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
            guard isBulk, selected.count(where: { self.isBulk($0.candidate) && !$0.candidate.isBesidePages }) >= bulkShare else { return false }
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
    /// then neither. Then the higher coverage leads, and among confident
    /// chunks the higher cosine; otherwise fused order stands. Coverage is
    /// compared before the cosine on purpose: a chunk holding most of the
    /// question's own words (coverage 0.6, cosine 0.3) leads one only close
    /// in meaning (coverage 0, cosine 0.9), since the words name what was
    /// asked and a cosine only says the topic is near.
    ///
    /// Coverage is the keyword list's, or the chunk's raw coverage
    /// (`rawCoverage`) when that is higher: a chunk outside the keyword
    /// list's top candidates has no keyword signals at all, though it may
    /// hold the question's words the document's title does not (scale
    /// diagnosis 3, RC5). The document's title and metadata count for all
    /// its chunks alike, so between them only the words of their own text
    /// make a difference.
    private static func leadingWithStrongestChunk(
        _ ranked: [Candidate],
        configuration: RetrievalConfiguration
    ) -> [Candidate] {
        var positions = [UUID: [Int]]()
        for (position, candidate) in ranked.enumerated() {
            positions[candidate.chunk.documentID, default: []].append(position)
        }
        var result = ranked
        for places in positions.values where places.count > 1 {
            let strongestFirst = places.sorted { lhs, rhs in
                let left = ranked[lhs]
                let right = ranked[rhs]
                let leftStrength = matchStrength(left, configuration: configuration)
                let rightStrength = matchStrength(right, configuration: configuration)
                if leftStrength != rightStrength { return leftStrength > rightStrength }
                // Coverage decides at every strength: between chunks of one
                // document it differs only by the question's words their
                // own text holds.
                if left.coverage != right.coverage { return left.coverage > right.coverage }
                if leftStrength > 0 {
                    let leftCosine = left.signals.cosineSimilarity ?? -1
                    let rightCosine = right.signals.cosineSimilarity ?? -1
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
    ///
    /// The leading record is the exception: its first `chunks` chunks are
    /// offered together, at its first chunk's place. A note or a message
    /// day is one of the user's own records, and when it leads the
    /// question's answer is often in its next chunk, which ranks below
    /// every other document's first (scale diagnosis 3, RC5).
    private static func documentsFirst(
        _ ordered: [Candidate],
        leadingRecord: UUID? = nil,
        chunks: Int = 1
    ) -> [Candidate] {
        var seen = Set<UUID>()
        var firsts = [Candidate]()
        var rest = [Candidate]()
        let leadingChunks = leadingRecord.map { record in
            Array(ordered.filter { $0.chunk.documentID == record }.prefix(max(1, chunks)))
        } ?? []
        for candidate in ordered {
            let documentID = candidate.chunk.documentID
            if documentID == leadingRecord, !leadingChunks.isEmpty {
                if seen.insert(documentID).inserted {
                    firsts += leadingChunks
                } else if !leadingChunks.contains(where: { $0.chunk.id == candidate.chunk.id }) {
                    rest.append(candidate)
                }
            } else if seen.insert(documentID).inserted {
                firsts.append(candidate)
            } else {
                rest.append(candidate)
            }
        }
        return firsts + rest
    }

    /// The leading record: the first candidate when it is of a non-bulk
    /// kind, or else the first non-bulk document whose strongest chunk is
    /// competitive. `nil` when there is none. It is shown whole when short
    /// (`wholeRecord`), and otherwise offers its further chunks at once
    /// (`documentsFirst`, `offersFurtherChunks`).
    private func leadingRecord(in ordered: [Candidate]) -> UUID? {
        guard let first = ordered.first else { return nil }
        if !isBulk(first) { return first.chunk.documentID }
        return ordered.first { !isBulk($0) && isCompetitive($0) }?.chunk.documentID
    }

    /// Whether the leading record offers its further chunks at once:
    /// `leadingRecordChunks` turns this off at 1 or less, and so does a
    /// per-document cap of one chunk.
    private var offersFurtherChunks: Bool {
        configuration.leadingRecordChunks > 1 && configuration.maximumEvidencePerDocument > 1
    }

    /// The leading record as one candidate holding its whole text, in place
    /// of its strongest chunk among `leading` (same chunk ID, fused score
    /// and place), when that text is at most `wholeLeadingRecordCharacters`
    /// and fits the budget; `nil` otherwise, and for a record whose one
    /// chunk is already all of it. The record's document is read into
    /// `documents`.
    ///
    /// Which of a document's chunks lead is chosen by the share of the
    /// question's words each holds (`leadingWithStrongestChunk`). A
    /// paraphrase ("the second item" for a numbered line) leaves the chunk
    /// holding the fact with the lowest share, below the two a note offers;
    /// a short record shown whole always shows it (final diagnosis, RC-A).
    ///
    /// The block holds the text of every candidate chunk of the record, so
    /// it carries their best signals (`absorbing`): the relevance gate's
    /// meaning checks read a block's cosine, and the chunk closest in
    /// meaning is not the one keyword coverage puts first. The candidates
    /// in the trace stay as they were.
    private func wholeRecord(
        _ record: UUID?,
        in leading: [Candidate],
        documents: inout [UUID: StoredDocument]
    ) async throws -> Candidate? {
        let maximum = min(configuration.wholeLeadingRecordCharacters, configuration.contextCharacterBudget)
        guard let record, maximum > 0,
              var candidate = leading.first(where: { $0.chunk.documentID == record })
        else { return nil }
        documents.merge(try await database.storedDocuments(ids: [record])) { read, _ in read }
        guard let document = documents[record],
              document.text.count <= maximum,
              document.text != candidate.chunk.text,
              document.text.contains(where: { !$0.isWhitespace })
        else { return nil }
        candidate.chunk = StoredChunk(
            id: candidate.chunk.id,
            documentID: candidate.chunk.documentID,
            sourceID: candidate.chunk.sourceID,
            text: document.text,
            startOffset: 0,
            endOffset: document.text.utf16.count,
            pageNumber: candidate.chunk.pageNumber
        )
        let absorbed = leading.filter { $0.chunk.documentID == record }
        candidate.signals = Self.absorbing(absorbed.map(\.signals), into: candidate.signals)
        candidate.rawCoverage = absorbed.compactMap(\.rawCoverage).max() ?? candidate.rawCoverage
        return candidate
    }

    /// `carrier`'s signals raised to the best of `others`: the highest
    /// cosine, keyword coverage and keyword score (with that score's
    /// scorer), and every keyword or title match any of them made. A block
    /// holding several chunks' text matches the question at least as well
    /// as each of them.
    static func absorbing(_ others: [RetrievalSignals], into carrier: RetrievalSignals) -> RetrievalSignals {
        var signals = carrier
        for other in others {
            if let cosine = other.cosineSimilarity, cosine > (signals.cosineSimilarity ?? -.infinity) {
                signals.cosineSimilarity = cosine
            }
            if let coverage = other.lexicalCoverage, coverage > (signals.lexicalCoverage ?? -.infinity) {
                signals.lexicalCoverage = coverage
            }
            if let score = other.lexicalScore, score > (signals.lexicalScore ?? -.infinity) {
                signals.lexicalScore = score
                signals.lexicalScorer = other.lexicalScorer
            }
            if let count = other.queryTermCount, signals.queryTermCount == nil {
                signals.queryTermCount = count
            }
            signals.matchedAllTerms = signals.matchedAllTerms || other.matchedAllTerms
            signals.titleOrMetadataMatched = signals.titleOrMetadataMatched || other.titleOrMetadataMatched
        }
        return signals
    }

    /// Every keyword matched (2), a confident keyword coverage or cosine
    /// (1), or neither (0). Coverage is the candidate's `coverage`: the
    /// keyword list's, or its raw coverage when that is higher.
    private static func matchStrength(_ candidate: Candidate, configuration: RetrievalConfiguration) -> Int {
        let signals = candidate.signals
        if signals.matchedAllTerms || candidate.rawCoverage == 1 { return 2 }
        if candidate.coverage >= configuration.confidentLexicalCoverage
            || (signals.cosineSimilarity ?? -1) >= configuration.confidentSemanticSimilarity {
            return 1
        }
        return 0
    }

    /// Share of `terms` (`EvidencePresentation.matchTerms` of the question)
    /// that a chunk's document title, metadata or text holds, folded as
    /// `EvidencePresentation.matchKey` folds words: the coverage keyword
    /// search would give the chunk, computed for any candidate, also one
    /// the keyword lists did not rank. `nil` when there are no terms.
    static func rawCoverage(
        of terms: Set<String>,
        title: String,
        metadata: [String: String],
        text: String
    ) -> Double? {
        guard !terms.isEmpty else { return nil }
        var remaining = terms
        for part in [title, text] + metadata.values {
            remaining.subtract(wordKeys(of: part))
            if remaining.isEmpty { break }
        }
        return Double(terms.count - remaining.count) / Double(terms.count)
    }

    /// The words of `text`, folded as `EvidencePresentation.matchKey`.
    static func wordKeys(of text: String) -> Set<String> {
        Set(text.split { !$0.isLetter && !$0.isNumber }.map { EvidencePresentation.matchKey(String($0)) })
    }

    /// Further copies of each recurring bulk document among `ordered`,
    /// read by one keyword search per group, for `collapsingRecurringDocuments`
    /// to weigh beside the copies already there.
    ///
    /// A notification sent a hundred times under one subject puts several
    /// copies among the candidates, all matching the question's words by
    /// their subject, while the copy that holds the fact is often not a
    /// candidate at all (scale diagnosis 3, RC5: mail-preview-app). So for
    /// each of the first `maximumProbedGroups` groups (by their first
    /// place) of two or more documents of which no copy holds every word
    /// of the question, chunks holding every word of the group's title and
    /// any word of the question that its title and sender do not hold are
    /// searched for within the group's sources (and `sourceIDs`, never
    /// beyond them), up to `recurringInstanceProbeLimit` chunks. A
    /// chunk found that belongs to a copy of the group (same kind, sender
    /// and folded title) and holds more of the question's words than any
    /// copy among the candidates joins them, with the keyword signals of
    /// that search and its raw coverage. It can only take one of the
    /// group's places: the collapse keeps the group's places and fills
    /// them with its strongest copies, so no other document loses a slot.
    /// A search that fails reads nothing.
    private func probeRecurringInstances(
        among ordered: [Candidate],
        headers: inout [UUID: StoredDocument],
        query: String,
        terms: Set<String>,
        sourceIDs: Set<UUID>?
    ) async -> [Candidate] {
        let limit = configuration.recurringInstanceProbeLimit
        guard limit > 0, configuration.maximumEvidencePerRecurringTitle > 0, !terms.isEmpty else { return [] }
        struct Group {
            var kind = ""
            var title = ""
            var shared = Set<String>()
            var documents = Set<UUID>()
            var sources = Set<UUID>()
            var bestCoverage = 0.0
            var weakestScore = Double.infinity
            var firstPlace = 0
        }
        var groups = [String: Group]()
        for (place, candidate) in ordered.enumerated() {
            let header = headers[candidate.chunk.documentID]
            guard let key = Self.recurrenceKey(of: candidate, header: header, configuration: configuration),
                  let header else { continue }
            var group = groups[key] ?? Group(
                kind: candidate.sourceKind,
                title: header.title,
                shared: Self.wordKeys(of: header.title).union(Self.wordKeys(of: header.metadata["sender"] ?? "")),
                firstPlace: place
            )
            group.documents.insert(candidate.chunk.documentID)
            group.sources.insert(candidate.chunk.sourceID)
            group.bestCoverage = max(group.bestCoverage, candidate.coverage)
            group.weakestScore = min(group.weakestScore, candidate.score)
            groups[key] = group
        }
        let known = Set(ordered.map(\.chunk.id))
        let questionTerms = LexicalQuery.terms(in: query)
        var probed = [Candidate]()
        var searches = 0
        // The groups that rank first, so the extra searches stay bounded.
        for (key, group) in groups.sorted(by: { $0.value.firstPlace < $1.value.firstPlace })
        where searches < Self.maximumProbedGroups && group.documents.count > 1 && group.bestCoverage < 1 {
            let words = questionTerms.filter { !group.shared.contains(EvidencePresentation.matchKey($0)) }
            let scope = sourceIDs.map { $0.intersection(group.sources) } ?? group.sources
            guard !words.isEmpty, !scope.isEmpty,
                  let matches = try? await database.searchLexicalChunks(
                      requiring: group.title,
                      anyOf: words.joined(separator: " "),
                      limit: limit,
                      sourceIDs: scope
                  )
            else { continue }
            searches += 1
            let fresh = matches.filter { !known.contains($0.chunk.id) && scope.contains($0.chunk.sourceID) }
            guard !fresh.isEmpty,
                  let found = try? await database.documentHeaders(ids: fresh.map(\.chunk.documentID))
            else { continue }
            for match in fresh {
                guard let header = found[match.chunk.documentID], !header.isDeleted else { continue }
                var candidate = Candidate(chunk: match.chunk, order: ordered.count + probed.count)
                candidate.sourceKind = group.kind
                guard Self.recurrenceKey(of: candidate, header: header, configuration: configuration) == key,
                      let coverage = Self.rawCoverage(of: terms, title: header.title, metadata: header.metadata, text: match.chunk.text),
                      coverage > group.bestCoverage
                else { continue }
                candidate.rawCoverage = coverage
                // The fused score of the group's weakest copy: it was
                // found only by this search.
                candidate.score = group.weakestScore.isFinite ? group.weakestScore : 0
                candidate.signals.lexicalScore = match.bm25
                candidate.signals.lexicalScorer = match.scorer
                candidate.signals.queryTermCount = questionTerms.count
                candidate.signals.lexicalCoverage = coverage
                candidate.signals.matchedAllTerms = coverage == 1
                candidate.signals.titleOrMetadataMatched = !group.shared.isDisjoint(with: terms)
                headers[match.chunk.documentID] = header
                probed.append(candidate)
            }
        }
        return probed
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
    /// Strongest: the higher `matchStrength`, then the higher coverage (the
    /// keyword list's, or the raw coverage when higher, so the copy whose
    /// own text holds more of the question's words wins whichever copy
    /// fusion ranked first), then the higher cosine to two decimals (copies
    /// of one mail differ further down only by noise), then the newest
    /// document, then fused order. Documents of other kinds, without a
    /// sender or a title, or under a title of their own are left as they
    /// are, and so is a group of one document, which the per-document cap
    /// already bounds. A limit of 0 or less turns this off.
    ///
    /// - Parameters:
    ///   - headers: The candidates' documents without their text, by ID; a
    ///     candidate whose document is missing is left as it is.
    ///   - probed: Further copies of the groups that are not among `ordered`
    ///     (`probeRecurringInstances`). They compete for a group's places
    ///     and add none; one of a group not among `ordered` is dropped.
    private static func collapsingRecurringDocuments(
        _ ordered: [Candidate],
        headers: [UUID: StoredDocument],
        probed: [Candidate] = [],
        configuration: RetrievalConfiguration
    ) -> [Candidate] {
        let keep = configuration.maximumEvidencePerRecurringTitle
        guard keep > 0 else { return ordered }
        // Places in `ordered` first, then the probed copies, so fused order
        // stays the last tie-breaker.
        let pool = ordered + probed
        var groups = [String: [Int]]()
        var extra = [String: [Int]]()
        for (index, candidate) in pool.enumerated() {
            guard let key = recurrenceKey(of: candidate, header: headers[candidate.chunk.documentID], configuration: configuration)
            else { continue }
            if index < ordered.count {
                groups[key, default: []].append(index)
            } else {
                extra[key, default: []].append(index)
            }
        }
        func isStronger(_ lhs: Int, than rhs: Int) -> Bool {
            let left = pool[lhs]
            let right = pool[rhs]
            let leftStrength = matchStrength(left, configuration: configuration)
            let rightStrength = matchStrength(right, configuration: configuration)
            if leftStrength != rightStrength { return leftStrength > rightStrength }
            let leftCoverage = left.coverage
            let rightCoverage = right.coverage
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
            let header = headers[pool[place].chunk.documentID]
            return header?.modifiedAt ?? header?.createdAt ?? .distantPast
        }
        var replacement = [Int: Candidate]()
        var removed = Set<Int>()
        for (key, places) in groups {
            var bestOfDocument = [UUID: Int]()
            for place in places + extra[key, default: []] {
                let documentID = pool[place].chunk.documentID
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
                    replacement[place] = pool[kept[index]]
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
        ).maskingSecrets()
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
    /// The chunk; for a short leading record shown whole
    /// (`HybridEvidenceRetriever.wholeRecord`), its strongest chunk's
    /// identity with the record's whole text.
    var chunk: StoredChunk
    /// First-seen order, the last tie-breaker.
    let order: Int
    /// `StoredSource.kind`, set once the sources are read.
    var sourceKind = ""
    var score: Double = 0
    var signals = RetrievalSignals.none
    /// Share of the question's words its document's title, metadata or
    /// its own text holds (`HybridEvidenceRetriever.rawCoverage`), set once
    /// the titles are read; `nil` when unknown. Used only to choose among
    /// a document's chunks and among a recurring mail's copies; never a
    /// signal the relevance gate reads.
    var rawCoverage: Double?
    /// A chunk of a record the question's wording points at
    /// (`LeadingRecordSearch`).
    var isPointedAt = false
    /// One of those read because pages lead (`besidesPages`): it takes none
    /// of the places of the pages themselves.
    var isBesidePages = false

    /// The keyword list's coverage, or the raw coverage when higher.
    var coverage: Double {
        max(signals.lexicalCoverage ?? 0, rawCoverage ?? 0)
    }
}

/// Where `HybridEvidenceRetriever.probeRecurringInstances` may read: the
/// search's own source scope (`nil`: every source).
private struct ProbeScope: Sendable {
    let sourceIDs: Set<UUID>?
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
