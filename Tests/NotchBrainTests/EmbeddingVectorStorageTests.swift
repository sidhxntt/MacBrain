import Foundation
import Testing
@testable import NotchBrain

/// What is embedded: the index identifier, task prefixes and the chunk header.
struct EmbeddingInputTests {
    @Test
    func identifierNamesModelPrefixSchemeHeaderSchemeAndStorageFormat() {
        #expect(
            EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")
                == "nomic-embed-text|prefix:nomic-search-v1|dim:mrl-256-of-768|header:title-date-kind-v1|format:f32le-unit-v1"
        )
        #expect(
            EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed")
                == "test-embed|prefix:none|dim:native|header:title-date-kind-v1|format:f32le-unit-v1"
        )
        // The old identifier was the bare model name, so every old vector is stale.
        #expect(EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text") != "nomic-embed-text")
    }

    @Test
    func identifierIsTheSameWithAndWithoutTheLatestTag() {
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")

        #expect(EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text:latest") == identifier)
        #expect(EmbeddingIndex.currentIdentifier(embeddingModel: " Nomic-Embed-Text:LATEST\n") == identifier)
        // Another tag can be another model, so it is another index.
        #expect(EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text:v1.5") != identifier)
        #expect(EmbeddingIndex.currentIdentifier(embeddingModel: "mxbai-embed-large") != identifier)
    }

    @Test
    func prefixesAreChosenByModelFamily() {
        for model in ["nomic-embed-text", "nomic-embed-text:latest", "nomic-embed-text:v1.5", "library/nomic-embed-text:latest"] {
            let configuration = EmbeddingModelConfiguration.resolve(model)
            #expect(configuration.prefixes == .nomicSearch)
            #expect(configuration.queryInput("where is the lease") == "search_query: where is the lease")
            #expect(configuration.documentInput(header: "Lease | file", text: "Signed in May.")
                == "search_document: Lease | file\nSigned in May.")
            #expect(configuration.documentInput(header: "", text: "Signed in May.") == "search_document: Signed in May.")
        }
        for model in ["mxbai-embed-large", "test-embed", "nomic-embed-text-v2-moe", ""] {
            let configuration = EmbeddingModelConfiguration.resolve(model)
            #expect(configuration.prefixes == .none)
            #expect(configuration.queryInput("where is the lease") == "where is the lease")
            #expect(configuration.documentInput(header: "Lease | file", text: "Signed in May.") == "Lease | file\nSigned in May.")
        }
    }

    /// nomic-embed-text v1.5 is stored at 256 of its 768 dimensions, by the
    /// model card's recipe: layer norm, keep the leading part, normalise.
    @Test
    func matryoshkaModelsKeepTheLeadingDimensionsAfterLayerNorm() {
        let output = SyntheticEmbeddingVectors(dimension: 768).vector(stream: 3, index: 11).map { $0 * 7 + 0.02 }
        // The recipe written out: F.layer_norm (eps 1e-5), [:256], F.normalize.
        let mean = output.reduce(0, +) / 768
        let variance = output.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) } / 768
        let layerNormed = output.map { ($0 - mean) / (variance + 1e-5).squareRoot() }
        let reference = EmbeddingVectorCodec.normalized(Array(layerNormed.prefix(256)))

        for model in ["nomic-embed-text", "nomic-embed-text:latest", "nomic-embed-text:v1.5"] {
            let configuration = EmbeddingModelConfiguration.resolve(model)
            #expect(configuration.dimensions == .nomicMatryoshka256)
            let stored = EmbeddingVectorCodec.normalized(configuration.storedVector(from: output))
            #expect(stored.count == 256)
            #expect(zip(stored, reference).allSatisfy { abs($0 - $1) < 1e-5 })
            // An output of another size is not a v1.5 output: left whole.
            #expect(configuration.storedVector(from: [3, 4]) == [3, 4])
        }
        // Not known to be Matryoshka-trained: every component is kept.
        for model in ["nomic-embed-text:v1", "mxbai-embed-large", "test-embed"] {
            let configuration = EmbeddingModelConfiguration.resolve(model)
            #expect(configuration.dimensions == .native)
            #expect(configuration.storedVector(from: output) == output)
        }
        #expect(EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text:v1").contains("|dim:native|"))
    }

    @Test(.timeLimit(.minutes(1)))
    func chunksAndQuestionsOfAMatryoshkaModelAreBothStoredAndComparedAt256Dimensions() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        let chunk = try await fixture.addChunk(sourceID: sourceID, text: "Signed in May.")
        let provider = RecordingEmbeddingProvider(vector: SyntheticEmbeddingVectors(dimension: 768).vector(stream: 1, index: 1))

        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: provider, embeddingModel: "nomic-embed-text:latest")

        #expect(try fixture.sqlite("SELECT length(vector) FROM embeddings;") == "1024")
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")
        let query = EmbeddingModelConfiguration.resolve("nomic-embed-text").storedVector(from: provider.vector)
        let matches = try await fixture.database.nearestChunkMatches(to: query, indexIdentifier: identifier, limit: 5).matches
        #expect(matches.map(\.chunk) == [chunk])
        #expect(abs((matches.first?.cosineSimilarity ?? 0) - 1) < 1e-3)
        // The untruncated output has another dimension and cannot be compared:
        // the query is refused, and the cached vectors stay.
        let refused = try await fixture.database.nearestChunkMatches(to: provider.vector, indexIdentifier: identifier, limit: 5)
        #expect(refused.failed)
        #expect(refused.matches.isEmpty)
        #expect(await fixture.database.vectorIndexStatistics().cachedVectorCount == 1)
        // The retriever truncates the question the same way.
        let result = try await HybridEvidenceRetriever(
            database: fixture.database, provider: provider, embeddingModel: "nomic-embed-text"
        ).search("unrelated words entirely", sourceIDs: [sourceID])
        #expect(result.evidence.map(\.chunkID) == [chunk.id])
    }

    @Test
    func headerIsOneLineOfTitleIsoDateAndKind() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let date = Date(timeIntervalSince1970: 1_793_707_200) // 2026-11-03 12:00 UTC

        #expect(EmbeddingInput.header(title: "Budget review", date: date, sourceKind: "appleMail", timeZone: utc)
            == "Budget review | 2026-11-03 | email")
        #expect(EmbeddingInput.header(title: "  Budget\n review\tQ3 ", date: nil, sourceKind: "appleNotes", timeZone: utc)
            == "Budget review Q3 | note")
        #expect(EmbeddingInput.header(title: "", date: date, sourceKind: "gitRepository", timeZone: utc)
            == "2026-11-03 | code repository")
        #expect(EmbeddingInput.header(title: "", date: nil, sourceKind: "", timeZone: utc).isEmpty)
        // The calendar day is the user's, not UTC's.
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(EmbeddingInput.header(
            title: "", date: Date(timeIntervalSince1970: 1_793_707_200 + 5 * 3_600), sourceKind: "folder", timeZone: tokyo
        ) == "2026-11-04 | file")

        let long = EmbeddingInput.header(
            title: String(repeating: "x", count: 500), date: nil, sourceKind: "folder", timeZone: utc
        )
        #expect(long == String(repeating: "x", count: EmbeddingInput.maximumTitleLength) + " | file")
        #expect(!long.contains("\n"))
    }

    @Test
    func everyConnectorKindHasAHeaderLabel() {
        for kind in SourceConnectorKind.allCases {
            let label = EmbeddingInput.kindLabel(for: kind.rawValue)
            #expect(!label.isEmpty)
            #expect(label != kind.rawValue, "\(kind.rawValue) needs a plain-language label")
        }
        #expect(EmbeddingInput.kindLabel(for: "notes") == "notes")
    }

    @Test(.timeLimit(.minutes(1)))
    func chunksAreEmbeddedWithDocumentPrefixAndHeaderAndQuestionsWithQueryPrefix() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        let modifiedAt = Date(timeIntervalSince1970: 1_793_707_200)
        let chunk = try await fixture.addChunk(
            sourceID: sourceID, kind: "appleMail", title: "Budget\n review", text: "The budget grew by a tenth.",
            modifiedAt: modifiedAt
        )
        let provider = RecordingEmbeddingProvider(vector: SyntheticEmbeddingVectors(dimension: 768).vector(stream: 1, index: 1))
        let coordinator = IndexingJobCoordinator(database: fixture.database)

        await coordinator.processPending(using: provider, embeddingModel: "nomic-embed-text:latest")

        let header = EmbeddingInput.header(title: "Budget review", date: modifiedAt, sourceKind: "appleMail")
        #expect(header.hasPrefix("Budget review | 2026-11-0"))
        #expect(header.hasSuffix(" | email"))
        #expect(await provider.log.inputs == ["search_document: \(header)\nThe budget grew by a tenth."])

        // Stored under the identifier of the untagged name, and recorded for
        // the diagnostics script.
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")
        #expect(try await fixture.database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 1, liveChunkCount: 1))
        #expect(try await fixture.database.metadata(EmbeddingIndex.metadataKey) == identifier)

        // A question that shares no word with the chunk still finds it by
        // meaning, and is embedded as typed with the query prefix.
        let retriever = HybridEvidenceRetriever(
            database: fixture.database, provider: provider, embeddingModel: "nomic-embed-text"
        )
        let result = try await retriever.search("How's   spending?", sourceIDs: [sourceID])
        #expect(await provider.log.inputs.last == "search_query: How's spending?")
        #expect(result.evidence.map(\.chunkID) == [chunk.id])
    }

    @Test(.timeLimit(.minutes(1)))
    func aModelWithoutConfiguredPrefixesGetsHeaderAndTextOnly() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        try await fixture.addChunk(sourceID: sourceID, kind: "folder", title: "Lease", text: "Signed in May.")
        let provider = RecordingEmbeddingProvider(vector: [1, 0])

        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: provider, embeddingModel: "test-embed")
        _ = try await HybridEvidenceRetriever(database: fixture.database, provider: provider, embeddingModel: "test-embed")
            .search("when was the lease signed", sourceIDs: [sourceID])

        #expect(await provider.log.inputs == ["Lease | file\nSigned in May.", "when was the lease signed"])
    }

    /// One helper turns a question into a search: query prefix, the same
    /// part of the output that chunks store, and the matching identifier.
    @Test
    func aQuestionIsPreparedForSearchInOnePlace() throws {
        #expect(EmbeddingQuery.input(for: "  How's\n spending? ", embeddingModel: "nomic-embed-text:latest")
            == "search_query: How's spending?")
        #expect(EmbeddingQuery.input(for: "How's spending?", embeddingModel: "test-embed") == "How's spending?")

        let output = SyntheticEmbeddingVectors(dimension: 768).vector(stream: 4, index: 2)
        let query = try EmbeddingQuery.prepared(fromQueryOutput: output, embeddingModel: "nomic-embed-text")
        #expect(query.vector == EmbeddingModelConfiguration.resolve("nomic-embed-text").storedVector(from: output))
        #expect(query.vector.count == 256)
        #expect(query.indexIdentifier == EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text"))

        // Another output size is another model: stored and searched whole,
        // under an identifier that says so.
        let other = try EmbeddingQuery.prepared(fromQueryOutput: [Float](repeating: 0.1, count: 1_023) + [1], embeddingModel: "nomic-embed-text")
        #expect(other.vector.count == 1_024)
        #expect(other.indexIdentifier.contains("|dim:native-1024|"))
        #expect(other.indexIdentifier != query.indexIdentifier)
        #expect(EmbeddingIndex.identifier(embeddingModel: "nomic-embed-text", outputDimension: 768)
            == EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text"))
        // A model that is not truncated keeps one identifier for any size.
        #expect(EmbeddingIndex.identifier(embeddingModel: "test-embed", outputDimension: 3)
            == EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed"))

        for unusable: [Float] in [[], [0, 0], [.nan, 1], [1, .infinity], [Float](repeating: 0.25, count: 768)] {
            #expect(throws: EmbeddingQueryError.unusableOutput) {
                try EmbeddingQuery.prepared(fromQueryOutput: unusable, embeddingModel: "nomic-embed-text")
            }
        }
    }

    /// An output with no direction or a non-finite value is never stored: the
    /// batch is split until the input stands alone, and it is set aside.
    @Test(.timeLimit(.minutes(1)))
    func unusableOutputsAreSetAsideNotStored() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        for text in ["alpha", "zero output", "nan output", "delta"] {
            try await fixture.addChunk(sourceID: sourceID, text: text)
        }
        let provider = ScriptedEmbeddingProvider { input in
            if input.contains("zero output") { return [0, 0] }
            if input.contains("nan output") { return [.nan, 1] }
            return [3, 4]
        }

        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: provider, embeddingModel: "test-embed")

        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embeddings;") == "2")
        #expect(try fixture.sqlite("SELECT DISTINCT hex(vector) FROM embeddings;") == "9A99193FCDCC4C3F")
        #expect(try fixture.sqlite("SELECT COUNT(*) || ' ' || category FROM embedding_failures;") == "2 unusable-output")
        #expect(try await fixture.database.embeddingCoverage(indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed"))[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 2, liveChunkCount: 4, skippedChunkCount: 2))
    }

    /// A model that gives no direction for anything is the model's fault:
    /// nothing is stored and no chunk is blamed.
    @Test(.timeLimit(.minutes(1)))
    func aModelWithNoUsableOutputStoresNothingAndBlamesNoChunk() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        for text in ["alpha", "beta", "gamma"] {
            try await fixture.addChunk(sourceID: sourceID, text: text)
        }

        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: ScriptedEmbeddingProvider { _ in [0, 0] }, embeddingModel: "test-embed")

        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embeddings;") == "0")
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embedding_failures;") == "0")
    }

    /// The model under the configured name returns another size than the
    /// configuration expects. Its vectors are not stored under an identifier
    /// that claims the expected size: they go under one for the size they
    /// have, which also makes the vectors of the old size stale.
    @Test(.timeLimit(.minutes(1)))
    func anUnexpectedOutputSizeIsStoredUnderAnIdentifierForThatSize() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        let chunk = try await fixture.addChunk(sourceID: sourceID, text: "Signed in May.")
        let configured = EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")
        let resized = EmbeddingIndex.identifier(embeddingModel: "nomic-embed-text", outputDimension: 1_024)
        let wide = ScriptedEmbeddingProvider { _ in SyntheticEmbeddingVectors(dimension: 1_024).vector(stream: 1, index: 1) }

        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: wide, embeddingModel: "nomic-embed-text")

        #expect(try fixture.sqlite("SELECT index_identifier || ' ' || length(vector) FROM embeddings;") == "\(resized) 4096")
        #expect(try await fixture.database.embeddingCoverage(indexIdentifier: configured)[sourceID]?.embeddedChunkCount == 0)
        #expect(try await fixture.database.metadata(EmbeddingIndex.metadataKey) == resized)
        #expect(try await fixture.database.metadata(EmbeddingIndex.outputDimensionMetadataKey) == "nomic-embed-text|1024")
        // The question goes through the same helper and lands on the same identifier.
        let result = try await HybridEvidenceRetriever(database: fixture.database, provider: wide, embeddingModel: "nomic-embed-text")
            .search("unrelated words entirely", sourceIDs: [sourceID])
        #expect(result.evidence.map(\.chunkID) == [chunk.id])
        #expect(result.semanticSearch?.matchCount == 1)

        // After a relaunch the size is remembered: nothing is embedded again.
        let afterRelaunch = ScriptedEmbeddingProvider { _ in SyntheticEmbeddingVectors(dimension: 1_024).vector(stream: 1, index: 1) }
        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: afterRelaunch, embeddingModel: "nomic-embed-text")
        #expect(await afterRelaunch.log.inputs.isEmpty)

        // The expected model comes back: everything is embedded again under
        // the configured identifier.
        let expected = ScriptedEmbeddingProvider { _ in SyntheticEmbeddingVectors(dimension: 768).vector(stream: 1, index: 1) }
        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: expected, embeddingModel: "nomic-embed-text")
        #expect(try fixture.sqlite("SELECT index_identifier || ' ' || length(vector) FROM embeddings;") == "\(configured) 1024")
        // Nothing unusual is remembered any more, so passes stop checking.
        #expect(try await fixture.database.metadata(EmbeddingIndex.outputDimensionMetadataKey) == "")
    }
}

/// How vectors are stored and searched in SQLite.
struct EmbeddingVectorStorageTests {
    private static let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed")

    @Test
    func vectorsAreStoredAsUnitLengthLittleEndianFloat32() async throws {
        let fixture = try VectorFixture()
        try await fixture.addChunk(sourceID: UUID(), text: "three four five", vector: [3, 4], identifier: Self.identifier)

        // 0.6 = 0x3F19999A and 0.8 = 0x3F4CCCCD, least significant byte first.
        #expect(try fixture.sqlite("SELECT hex(vector) || ' ' || length(vector) FROM embeddings;") == "9A99193FCDCC4C3F 8")
        #expect(EmbeddingVectorCodec.decode(EmbeddingVectorCodec.encode([3, 4])) == [0.6, 0.8])
        #expect(EmbeddingVectorCodec.decode(EmbeddingVectorCodec.encode([0, 0])) == [0, 0])
        #expect(EmbeddingVectorCodec.decode(EmbeddingVectorCodec.encode([.nan, 1])) == [0, 0])
        #expect(EmbeddingVectorCodec.encode([Float](repeating: 0.5, count: 768)).count == 3_072)
    }

    @Test
    func matchesCarryRawCosineSimilarityBestFirst() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        let same = try await fixture.addChunk(sourceID: sourceID, text: "same direction", vector: [10, 0], identifier: Self.identifier)
        let near = try await fixture.addChunk(sourceID: sourceID, text: "near", vector: [3, 4], identifier: Self.identifier)
        let across = try await fixture.addChunk(sourceID: sourceID, text: "orthogonal", vector: [0, 2], identifier: Self.identifier)
        let opposite = try await fixture.addChunk(sourceID: sourceID, text: "opposite", vector: [-1, 0], identifier: Self.identifier)

        let result = try await fixture.database.nearestChunkMatches(
            to: [0.5, 0], indexIdentifier: Self.identifier, limit: 10
        )
        let matches = result.matches

        #expect(matches.map(\.chunk) == [same, near, across, opposite])
        #expect(result.searchedSourceIDs == [sourceID])
        #expect(result.summary == VectorSearchSummary(matchCount: 4, searchedSourceCount: 1))
        let expected: [Float] = [1, 0.6, 0, -1]
        for (match, cosine) in zip(matches, expected) {
            // Scored from 16-bit components held in memory.
            #expect(abs(match.cosineSimilarity - cosine) < 1e-3)
        }
        #expect(try await fixture.database.nearestChunks(to: [0.5, 0], indexIdentifier: Self.identifier, limit: 2) == [same, near])
        #expect(try await fixture.database.nearest(to: [0.5, 0], indexIdentifier: Self.identifier, limit: 1) == [same.id])
    }

    @Test
    func aQueryIsOnlyComparedWithVectorsOfItsOwnIdentifierAndDimension() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        let stale = "test-embed"
        let current = try await fixture.addChunk(sourceID: sourceID, text: "current", vector: [0.6, 0.8], identifier: Self.identifier)
        // Closer to the query, but written by another scheme.
        let old = try await fixture.addChunk(sourceID: sourceID, text: "old scheme", vector: [1, 0], identifier: stale)
        // Same identifier, another dimension (the model was replaced under one name).
        try await fixture.addChunk(sourceID: sourceID, text: "other dimension", vector: [1, 0, 0], identifier: Self.identifier)

        #expect(try await fixture.database.nearestChunks(to: [1, 0], indexIdentifier: Self.identifier, limit: 10) == [current])
        #expect(try await fixture.database.nearestChunks(to: [1, 0], indexIdentifier: stale, limit: 10) == [old])
        #expect(try await fixture.database.nearestChunks(to: [1, 0], indexIdentifier: "unknown", limit: 10).isEmpty)
    }

    @Test
    func searchIsLimitedToTheRequestedSourcesAndLiveChunks() async throws {
        let fixture = try VectorFixture()
        let allowed = UUID()
        let other = UUID()
        let mine = try await fixture.addChunk(sourceID: allowed, text: "allowed", vector: [0.6, 0.8], identifier: Self.identifier)
        let theirs = try await fixture.addChunk(sourceID: other, text: "other source", vector: [1, 0], identifier: Self.identifier)
        try await fixture.addChunk(
            sourceID: allowed, text: "soft-deleted document", vector: [1, 0], identifier: Self.identifier, isDeleted: true
        )

        #expect(try await fixture.database.nearestChunks(
            to: [1, 0], indexIdentifier: Self.identifier, limit: 10, sourceIDs: [allowed]
        ) == [mine])
        #expect(try await fixture.database.nearestChunks(
            to: [1, 0], indexIdentifier: Self.identifier, limit: 10, sourceIDs: []
        ).isEmpty)
        #expect(try await fixture.database.nearestChunks(
            to: [1, 0], indexIdentifier: Self.identifier, limit: 10, sourceIDs: [UUID()]
        ).isEmpty)
        #expect(try await fixture.database.nearestChunks(to: [1, 0], indexIdentifier: Self.identifier, limit: 10) == [theirs, mine])
    }

    @Test
    func everyVectorWriteAndDeleteInvalidatesOnlyItsSource() async throws {
        let fixture = try VectorFixture()
        let first = UUID()
        let second = UUID()
        let a1 = try await fixture.addChunk(sourceID: first, text: "a1", vector: [1, 0], identifier: Self.identifier)
        let a2 = try await fixture.addChunk(sourceID: first, text: "a2", vector: [0, 1], identifier: Self.identifier)
        let b1 = try await fixture.addChunk(sourceID: second, text: "b1", vector: [0.8, 0.6], identifier: Self.identifier)
        func search() async throws -> [UUID] {
            try await fixture.database.nearest(to: [1, 0], indexIdentifier: Self.identifier, limit: 10)
        }
        func statistics() async -> EmbeddingVectorIndex.Statistics {
            await fixture.database.vectorIndexStatistics()
        }

        #expect(try await search() == [a1.id, b1.id, a2.id])
        #expect(await statistics().segmentLoads == 2)
        #expect(await statistics().vectorsRead == 3)
        #expect(try await search() == [a1.id, b1.id, a2.id])
        #expect(await statistics().vectorsRead == 3) // nothing changed: nothing read

        // A vector written later (the backfill) is found, and it is the only
        // one read: neither source is loaded again.
        let a3 = try await fixture.addChunk(sourceID: first, text: "a3", vector: nil, identifier: Self.identifier)
        #expect(try await fixture.database.saveEmbeddings([
            StoredEmbedding(chunkID: a3.id, vector: [0.9, 0.1], indexIdentifier: Self.identifier)
        ]) == 1)
        #expect(try await search() == [a1.id, a3.id, b1.id, a2.id])
        #expect(await statistics().segmentLoads == 2)
        #expect(await statistics().incrementalRefreshes == 1)
        #expect(await statistics().vectorsRead == 4)

        // Re-embedding a chunk (upsert) replaces its row: the old row ID is
        // found missing and the new vector read, without reading the source
        // again.
        try await fixture.database.upsert(StoredEmbedding(chunkID: a2.id, vector: [1, 0.05], indexIdentifier: Self.identifier))
        #expect(try await search() == [a1.id, a2.id, a3.id, b1.id])
        #expect(await statistics().segmentLoads == 2)
        #expect(await statistics().incrementalRefreshes == 2)
        #expect(await statistics().rowIDScans == 1)
        #expect(await statistics().vectorsRead == 5)

        // Deleting a chunk removes its vector.
        try await fixture.database.remove(chunkID: a1.id)
        #expect(try await search() == [a2.id, a3.id, b1.id])
        #expect(await statistics().segmentLoads == 2)
        #expect(await statistics().rowIDScans == 2)

        // A re-sync that replaces a document cascades to its vectors.
        try await fixture.replaceDocument(of: b1, text: "b1 rewritten")
        #expect(try await search() == [a2.id, a3.id])
        #expect(await statistics().segmentLoads == 2)
        #expect(await statistics().vectorsRead == 5)

        // Removing a source removes everything of it, its change counters
        // included, and the index lets go of it.
        try await fixture.database.remove(sourceID: first)
        #expect(try await search().isEmpty)
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embedding_revisions WHERE source_id = '\(first.uuidString)';") == "0")
        #expect(await fixture.database.vectorIndexStatistics().cachedVectorCount == 0)
    }

    /// Re-embedding a whole source under a new identifier (a model or scheme
    /// change) replaces its vectors batch by batch. The vectors deleted are
    /// those of the old identifier, so the cache of the new one only ever
    /// grows: one load, then one small read per batch.
    @Test(.timeLimit(.minutes(1)))
    func aLongReembedBackfillDoesNotReloadPerBatch() async throws {
        let fixture = try VectorFixture()
        let sourceID = UUID()
        let old = "old-model|prefix:none"
        let generator = SyntheticEmbeddingVectors(dimension: 8)
        let chunks = try await fixture.addDocument(
            sourceID: sourceID,
            chunkTexts: (0..<320).map { "passage \($0)" },
            vectors: (0..<320).map { generator.vector(stream: 1, index: $0) },
            identifier: old
        )
        try await fixture.database.saveEmbeddings(chunks.prefix(32).enumerated().map {
            StoredEmbedding(chunkID: $1.id, vector: generator.vector(stream: 2, index: $0), indexIdentifier: Self.identifier)
        })
        #expect(try await fixture.database.nearestChunkMatches(
            to: generator.vector(stream: 2, index: 5), indexIdentifier: Self.identifier, limit: 1
        ).matches.first?.chunk == chunks[5])

        for batch in 1..<10 {
            let range = (batch * 32)..<((batch + 1) * 32)
            try await fixture.database.saveEmbeddings(range.map {
                StoredEmbedding(chunkID: chunks[$0].id, vector: generator.vector(stream: 2, index: $0), indexIdentifier: Self.identifier)
            })
            let newest = range.upperBound - 1
            #expect(try await fixture.database.nearestChunkMatches(
                to: generator.vector(stream: 2, index: newest), indexIdentifier: Self.identifier, limit: 1
            ).matches.first?.chunk == chunks[newest])
        }

        let statistics = await fixture.database.vectorIndexStatistics()
        #expect(statistics.segmentLoads == 1)
        #expect(statistics.incrementalRefreshes == 9)
        #expect(statistics.rowIDScans == 0)
        #expect(statistics.vectorsRead == 320)
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embeddings WHERE index_identifier = '\(old)';") == "0")
    }

    /// An update that moves a vector to another source or identifier changes
    /// both: the one it left and the one it joined.
    @Test
    func anUpdateMovesTheCountersOfBothSides() async throws {
        let fixture = try VectorFixture()
        let first = UUID()
        let second = UUID()
        let chunk = try await fixture.addChunk(sourceID: first, text: "moved", vector: [1, 0], identifier: Self.identifier)
        try await fixture.addChunk(sourceID: second, text: "other", vector: [0, 1], identifier: Self.identifier)
        func counters() throws -> String {
            try fixture.sqlite(
                "SELECT source_id = '\(first.uuidString)', revision, removals, rewrites FROM embedding_revisions ORDER BY 1 DESC;"
            )
        }
        #expect(try counters() == "1|1|0|0\n0|1|0|0")

        _ = try fixture.sqlite("UPDATE embeddings SET source_id = '\(second.uuidString)' WHERE chunk_id = '\(chunk.id.uuidString)';", readOnly: false)
        // The old side lost a row; the new side gained one with an old row ID,
        // which only a full read finds.
        #expect(try counters() == "1|2|1|0\n0|2|0|1")

        _ = try fixture.sqlite("UPDATE embeddings SET updated_at = 1 WHERE chunk_id = '\(chunk.id.uuidString)';", readOnly: false)
        #expect(try counters() == "1|2|1|0\n0|3|1|2")
    }

    /// Removing a source takes its vectors, their change counters and its
    /// file fingerprints (migration 24's table) with it, and leaves another
    /// source's alone.
    @Test
    func removingASourceDropsItsVectorsCountersAndFingerprints() async throws {
        let fixture = try VectorFixture()
        let fingerprint = FileFingerprint(byteCount: 10, modifiedAt: Date(timeIntervalSinceReferenceDate: 780_000_000), documentExternalIDs: ["/work/a.md"])
        let removed = ConnectorRecord(
            kind: .folder, displayName: "Work",
            configuration: .init(localPath: "/work", initialSyncCompleted: true, fileFingerprints: ["/work/a.md": fingerprint]),
            status: .ready
        )
        let kept = ConnectorRecord(
            kind: .folder, displayName: "Other",
            configuration: .init(localPath: "/other", initialSyncCompleted: true, fileFingerprints: ["/other/b.md": fingerprint]),
            status: .ready
        )
        try await fixture.database.save(connectorRecord: removed)
        try await fixture.database.save(connectorRecord: kept)
        try await fixture.addChunk(sourceID: removed.id, text: "removed", vector: [1, 0], identifier: Self.identifier)
        let other = try await fixture.addChunk(sourceID: kept.id, text: "kept", vector: [0.8, 0.6], identifier: Self.identifier)
        #expect(try await fixture.database.nearest(to: [1, 0], indexIdentifier: Self.identifier, limit: 10).count == 2)

        try await fixture.database.remove(sourceID: removed.id)

        func count(_ table: String, _ sourceID: UUID) throws -> String {
            try fixture.sqlite("SELECT COUNT(*) FROM \(table) WHERE source_id = '\(sourceID.uuidString)';")
        }
        for table in ["embeddings", "embedding_revisions", "source_file_fingerprints"] {
            #expect(try count(table, removed.id) == "0", "\(table)")
            #expect(try count(table, kept.id) == "1", "\(table)")
        }
        #expect(try await fixture.database.connectorRecord(id: removed.id) == nil)
        #expect(try await fixture.database.connectorRecord(id: kept.id)?.configuration.fileFingerprints == ["/other/b.md": fingerprint])
        #expect(try await fixture.database.nearest(to: [1, 0], indexIdentifier: Self.identifier, limit: 10) == [other.id])
    }

    @Test
    func aVectorForAMissingChunkIsRejected() async throws {
        let fixture = try VectorFixture()
        try await fixture.database.migrate()

        await #expect(throws: (any Error).self) {
            try await fixture.database.upsert(
                StoredEmbedding(chunkID: UUID(), vector: [1, 0], indexIdentifier: Self.identifier)
            )
        }
    }

    /// A database as the previous build left it: schema 23, the old vector
    /// table (JSON vectors under the bare model name, no `source_id`, no
    /// change counters) and a chunk set aside under the old identifier.
    /// Opening it with this build must drop those vectors and re-embed every
    /// chunk, the set-aside one included, without the user doing anything.
    @Test(.timeLimit(.minutes(1)))
    func upgradingFromJSONVectorsReembedsEverythingThroughTheBackfill() async throws {
        let fixture = try VectorFixture()
        try await fixture.database.migrate(upTo: 23)
        let sourceID = UUID()
        let documentID = UUID()
        let chunkIDs = [UUID(), UUID(), UUID()]
        var statements = [
            "INSERT INTO sources(id, kind, display_name, created_at, updated_at) VALUES ('\(sourceID.uuidString)', 'folder', 'Work', 0, 0);",
            "INSERT INTO documents(id, source_id, external_id, title, text, source_label, content_hash, created_at, modified_at, is_deleted, metadata) VALUES ('\(documentID.uuidString)', '\(sourceID.uuidString)', 'plan.md', 'Plan', 'synthetic', 'Work', 'hash', NULL, NULL, 0, CAST('{}' AS BLOB));"
        ]
        for (offset, chunkID) in chunkIDs.enumerated() {
            statements.append("INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, is_deleted) VALUES ('\(chunkID.uuidString)', '\(documentID.uuidString)', '\(sourceID.uuidString)', 'passage \(offset)', \(offset), \(offset + 1), 0);")
            statements.append("INSERT INTO embeddings(chunk_id, vector, index_identifier, updated_at) VALUES ('\(chunkID.uuidString)', CAST('[0.6,0.8]' AS BLOB), 'nomic-embed-text', 0);")
        }
        statements.append("INSERT INTO embedding_failures(chunk_id, index_identifier, attempts, next_eligible_at, category, updated_at) VALUES ('\(chunkIDs[0].uuidString)', 'nomic-embed-text', 3, 99999999999, 'rejected', 0);")
        _ = try fixture.sqlite(statements.joined(separator: "\n"), readOnly: false)
        #expect(try fixture.sqlite("PRAGMA user_version;") == "23")
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embeddings;") == "3")
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM pragma_table_info('embeddings') WHERE name IN ('id', 'source_id');") == "0")
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM sqlite_master WHERE name = 'embedding_revisions';") == "0")

        try await fixture.database.migrate()

        #expect(await fixture.database.schemaVersion == NotchBrainDatabase.currentSchemaVersion)
        #expect(NotchBrainDatabase.currentSchemaVersion >= 25)
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embeddings;") == "0")
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM schema_migrations WHERE version = 25;") == "1")
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM pragma_table_info('embeddings') WHERE name IN ('id', 'source_id');") == "2")
        let schema = try fixture.sqlite("SELECT name FROM sqlite_master WHERE type IN ('index', 'trigger', 'table') ORDER BY name;")
        for name in [
            "embeddings_identifier_chunk_index", "embeddings_identifier_source_index", "embedding_revisions",
            "embeddings_revision_after_insert", "embeddings_revision_after_update", "embeddings_revision_after_delete"
        ] {
            #expect(schema.contains(name))
        }
        #expect(try fixture.sqlite("SELECT group_concat(name, ',') FROM pragma_table_info('embedding_revisions');")
            == "source_id,index_identifier,revision,removals,rewrites")
        #expect(try fixture.sqlite("SELECT sql LIKE '%AUTOINCREMENT%' FROM sqlite_master WHERE name = 'embeddings';") == "1")
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")
        #expect(try await fixture.database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 3))

        // The new table takes vectors and answers searches straight away.
        let output = SyntheticEmbeddingVectors(dimension: 768).vector(stream: 1, index: 1)
        let stored = EmbeddingModelConfiguration.resolve("nomic-embed-text").storedVector(from: output)
        #expect(try await fixture.database.saveEmbeddings([
            StoredEmbedding(chunkID: chunkIDs[1], vector: stored, indexIdentifier: identifier)
        ]) == 1)
        let first = try await fixture.database.nearestChunkMatches(to: stored, indexIdentifier: identifier, limit: 10)
        #expect(first.matches.map(\.chunk.id) == [chunkIDs[1]])
        #expect(first.searchedSourceIDs == [sourceID])
        #expect(try fixture.sqlite("SELECT revision || ' ' || removals || ' ' || rewrites FROM embedding_revisions WHERE index_identifier = '\(identifier)';") == "1 0 0")

        let provider = RecordingEmbeddingProvider(vector: output)
        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: provider, embeddingModel: "nomic-embed-text:latest")

        #expect(try await fixture.database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 3, liveChunkCount: 3))
        // Everything not yet embedded under the new identifier was re-embedded.
        #expect(await provider.log.inputs.count == 2)
        #expect(await provider.log.inputs.allSatisfy { $0.hasPrefix("search_document: Plan | file\npassage ") })
        // The marker written under the old identifier did not hold its chunk back.
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embedding_failures;") == "0")
        #expect(try fixture.sqlite("SELECT DISTINCT length(vector) || ' ' || index_identifier || ' ' || source_id FROM embeddings;")
            == "1024 \(identifier) \(sourceID.uuidString)")
        #expect(Set(try await fixture.database.nearest(to: stored, indexIdentifier: identifier, limit: 10)) == Set(chunkIDs))
    }

    /// The whole path a question takes after its embedding arrives: revision
    /// check, loading vectors from SQLite on first use, scoring, and reading
    /// the winning chunks. Prints the measured times. `NOTCHBRAIN_VECTOR_SCALE`
    /// raises the number of vectors (default 2,000) and
    /// `NOTCHBRAIN_VECTOR_DIMENSION` sets their size (default 256, what
    /// nomic-embed-text is stored at).
    @Test(.timeLimit(.minutes(30)))
    func sqliteBackedSearchLoadsEachSourceOnceThenAnswersFromMemory() async throws {
        let scale = ProcessInfo.processInfo.environment["NOTCHBRAIN_VECTOR_SCALE"].flatMap(Int.init) ?? 2_000
        let dimension = ProcessInfo.processInfo.environment["NOTCHBRAIN_VECTOR_DIMENSION"].flatMap(Int.init) ?? 256
        let sourceCount = 4
        let chunksPerDocument = 500
        let generator = SyntheticEmbeddingVectors(dimension: dimension, poolSize: max(1 << 18, 2 * scale + dimension + 1))
        let fixture = try VectorFixture()
        defer { fixture.removeFiles() } // up to hundreds of megabytes at a raised scale
        let sourceIDs = (0..<sourceCount).map { _ in UUID() }
        var planted: StoredChunk?
        var written = 0
        let seedStart = ContinuousClock.now
        while written < scale {
            let sourceIndex = (written / chunksPerDocument) % sourceCount
            let count = min(chunksPerDocument, scale - written)
            let chunks = try await fixture.addDocument(
                sourceID: sourceIDs[sourceIndex],
                chunkTexts: (0..<count).map { "synthetic passage \(written + $0)" },
                vectors: (0..<count).map { generator.vector(stream: 1, index: written + $0) },
                identifier: Self.identifier
            )
            if planted == nil, written + count > scale / 2 {
                planted = chunks[scale / 2 - written]
            }
            written += count
        }
        let seedMilliseconds = (ContinuousClock.now - seedStart).vectorTestMilliseconds
        let target = try #require(planted)
        let query = generator.vector(stream: 1, index: scale / 2)

        let coldStart = ContinuousClock.now
        var cold = try await fixture.database.nearestChunkMatches(
            to: query, indexIdentifier: Self.identifier, limit: 16, sourceIDs: Set(sourceIDs)
        )
        let firstAnswerMilliseconds = (ContinuousClock.now - coldStart).vectorTestMilliseconds
        await fixture.database.waitForVectorIndex()
        let coldMilliseconds = (ContinuousClock.now - coldStart).vectorTestMilliseconds
        if !cold.pendingSourceIDs.isEmpty {
            // At a raised scale the first search stops waiting for the load.
            cold = try await fixture.database.nearestChunkMatches(
                to: query, indexIdentifier: Self.identifier, limit: 16, sourceIDs: Set(sourceIDs)
            )
        }
        var samples: [Double] = []
        for _ in 0..<9 {
            let start = ContinuousClock.now
            let warm = try await fixture.database.nearestChunkMatches(
                to: query, indexIdentifier: Self.identifier, limit: 16, sourceIDs: Set(sourceIDs)
            )
            samples.append((ContinuousClock.now - start).vectorTestMilliseconds)
            #expect(warm == cold)
        }
        samples.sort()
        let statistics = await fixture.database.vectorIndexStatistics()
        // The same load again through a second connection: this time every
        // page of the file is in the system's file cache.
        let reopened = try NotchBrainDatabase(url: fixture.databaseURL)
        let reloadStart = ContinuousClock.now
        _ = try await reopened.nearestChunkMatches(
            to: query, indexIdentifier: Self.identifier, limit: 16, sourceIDs: Set(sourceIDs)
        )
        await reopened.waitForVectorIndex()
        let reloadMilliseconds = (ContinuousClock.now - reloadStart).vectorTestMilliseconds
        #expect(try await reopened.nearestChunkMatches(
            to: query, indexIdentifier: Self.identifier, limit: 16, sourceIDs: Set(sourceIDs)
        ) == cold)
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: fixture.databaseURL.path)[.size] as? Int) ?? 0
        print(String(
            format: "[vector-sqlite] %d x %d in %d sources: first search answered after %.1f ms, "
                + "load from SQLite done after %.1f ms, again on a new connection %.1f ms; "
                + "warm search median %.2f ms, worst %.2f ms; "
                + "cached %.1f MB; database file %.0f MB; seeding %.0f ms",
            scale, dimension, min(sourceCount, (scale + chunksPerDocument - 1) / chunksPerDocument),
            firstAnswerMilliseconds, coldMilliseconds, reloadMilliseconds, samples[samples.count / 2], samples[samples.count - 1],
            Double(statistics.cachedBytes) / 1_048_576, Double(fileBytes) / 1_048_576, seedMilliseconds
        ))

        #expect(cold.matches.count == min(16, scale))
        #expect(cold.matches.first?.chunk == target)
        #expect((cold.matches.first?.cosineSimilarity ?? 0) > 0.999)
        #expect(cold.pendingSourceIDs.isEmpty)
        #expect(statistics.cachedVectorCount == scale)
        #expect(statistics.segmentLoads == min(sourceCount, (scale + chunksPerDocument - 1) / chunksPerDocument))
        #expect(statistics.skippedSourceSearches == 0)
        // The responder gives the whole hybrid step 3 s, query embedding
        // included. Past 100,000 vectors the first load is only reported.
        #expect(firstAnswerMilliseconds < 3_000)
        if scale <= 100_000 {
            #expect(coldMilliseconds < 3_000)
        }
        #expect(samples[samples.count / 2] < 1_000)
    }
}

// MARK: - Fixtures

private struct VectorFixture {
    let databaseURL: URL
    let database: NotchBrainDatabase

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-vector-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        database = try NotchBrainDatabase(url: databaseURL)
    }

    /// One document holding one chunk, with a stored vector when `vector` is given.
    @discardableResult
    func addChunk(
        sourceID: UUID,
        kind: String = "folder",
        title: String = "Synthetic",
        text: String,
        vector: [Float]? = nil,
        identifier: String = "",
        modifiedAt: Date? = nil,
        isDeleted: Bool = false
    ) async throws -> StoredChunk {
        try await addDocument(
            sourceID: sourceID, kind: kind, title: title, chunkTexts: [text],
            vectors: vector.map { [$0] } ?? [], identifier: identifier, modifiedAt: modifiedAt, isDeleted: isDeleted
        )[0]
    }

    func addDocument(
        sourceID: UUID,
        kind: String = "folder",
        title: String = "Synthetic",
        chunkTexts: [String],
        vectors: [[Float]],
        identifier: String,
        modifiedAt: Date? = nil,
        isDeleted: Bool = false
    ) async throws -> [StoredChunk] {
        try await database.save(source: StoredSource(id: sourceID, kind: kind, displayName: "Synthetic source"))
        let document = StoredDocument(
            sourceID: sourceID, externalID: UUID().uuidString, title: title,
            text: chunkTexts.joined(separator: "\n"), sourceLabel: "Synthetic source",
            modifiedAt: modifiedAt, isDeleted: isDeleted
        )
        let chunks = chunkTexts.enumerated().map { offset, text in
            StoredChunk(documentID: document.id, sourceID: sourceID, text: text, startOffset: offset, endOffset: offset + 1)
        }
        try await database.replace(
            document: document,
            chunks: chunks,
            embeddings: zip(chunks, vectors).map {
                StoredEmbedding(chunkID: $0.id, vector: $1, indexIdentifier: identifier)
            }
        )
        return chunks
    }

    /// What a re-sync does to a changed document: its chunks are replaced.
    func replaceDocument(of chunk: StoredChunk, text: String) async throws {
        let existing = try #require(try await database.document(id: chunk.documentID))
        var document = existing
        document.text = text
        try await database.replace(
            document: document,
            chunks: [StoredChunk(documentID: document.id, sourceID: chunk.sourceID, text: text, startOffset: 0, endOffset: 1)],
            embeddings: []
        )
    }

    func removeFiles() {
        try? FileManager.default.removeItem(at: databaseURL.deletingLastPathComponent())
    }

    func sqlite(_ sql: String, readOnly: Bool = true) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = (readOnly ? ["-readonly"] : []) + [databaseURL.path, sql]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else { throw SQLiteCommandFailure(output: text) }
        return text
    }
}

private struct SQLiteCommandFailure: Error, CustomStringConvertible {
    let output: String
    var description: String { output }
}

private actor EmbeddingInputLog {
    private(set) var inputs: [String] = []

    func record(_ batch: [String]) {
        inputs.append(contentsOf: batch)
    }
}

/// Returns the vector `vector(for:)` gives each input and records the
/// inputs. The inputs here are synthetic test strings.
private struct ScriptedEmbeddingProvider: InferenceProvider {
    let log = EmbeddingInputLog()
    let vectorForInput: @Sendable (String) -> [Float]

    init(_ vectorForInput: @escaping @Sendable (String) -> [Float]) {
        self.vectorForInput = vectorForInput
    }

    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        if !input.contains("NotchBrain embedding model check") {
            await log.record(input)
        }
        return input.map { InferenceEmbedding(values: vectorForInput($0)) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// Returns one fixed vector for every input and records the inputs. The
/// inputs here are synthetic test strings.
private struct RecordingEmbeddingProvider: InferenceProvider {
    let log = EmbeddingInputLog()
    let vector: [Float]

    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        await log.record(input)
        return input.map { _ in InferenceEmbedding(values: vector) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
