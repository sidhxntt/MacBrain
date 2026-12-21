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
        let matches = try await fixture.database.nearestChunkMatches(to: query, indexIdentifier: identifier, limit: 5)
        #expect(matches.map(\.chunk) == [chunk])
        #expect(abs((matches.first?.cosineSimilarity ?? 0) - 1) < 1e-3)
        // The untruncated output has another dimension and cannot be compared.
        #expect(try await fixture.database.nearestChunkMatches(to: provider.vector, indexIdentifier: identifier, limit: 5).isEmpty)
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
        let provider = RecordingEmbeddingProvider(vector: [3, 4])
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

        let matches = try await fixture.database.nearestChunkMatches(
            to: [0.5, 0], indexIdentifier: Self.identifier, limit: 10
        )

        #expect(matches.map(\.chunk) == [same, near, across, opposite])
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

        // Re-embedding a chunk in place (upsert) reloads its source, alone.
        try await fixture.database.upsert(StoredEmbedding(chunkID: a2.id, vector: [1, 0.05], indexIdentifier: Self.identifier))
        #expect(try await search() == [a1.id, a2.id, a3.id, b1.id])
        #expect(await statistics().segmentLoads == 3)
        #expect(await statistics().vectorsRead == 7)

        // Deleting a chunk removes its vector.
        try await fixture.database.remove(chunkID: a1.id)
        #expect(try await search() == [a2.id, a3.id, b1.id])
        #expect(await statistics().segmentLoads == 4)

        // A re-sync that replaces a document cascades to its vectors.
        try await fixture.replaceDocument(of: b1, text: "b1 rewritten")
        #expect(try await search() == [a2.id, a3.id])
        #expect(await statistics().segmentLoads == 5)
        #expect(await statistics().vectorsRead == 9)

        // Removing a source removes everything of it.
        try await fixture.database.remove(sourceID: first)
        #expect(try await search().isEmpty)
        #expect(await fixture.database.vectorIndexStatistics().cachedVectorCount == 0)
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
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")
        #expect(try await fixture.database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 3))

        let provider = RecordingEmbeddingProvider(vector: [3, 4])
        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: provider, embeddingModel: "nomic-embed-text:latest")

        #expect(try await fixture.database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 3, liveChunkCount: 3))
        #expect(await provider.log.inputs.allSatisfy { $0.hasPrefix("search_document: Plan | file\npassage ") })
        // The marker written under the old identifier did not hold its chunk back.
        #expect(try fixture.sqlite("SELECT COUNT(*) FROM embedding_failures;") == "0")
        #expect(try fixture.sqlite("SELECT DISTINCT hex(vector) || ' ' || index_identifier || ' ' || source_id FROM embeddings;")
            == "9A99193FCDCC4C3F \(identifier) \(sourceID.uuidString)")
        #expect(Set(try await fixture.database.nearest(to: [3, 4], indexIdentifier: identifier, limit: 10)) == Set(chunkIDs))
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
        if cold.isEmpty {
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

        #expect(cold.count == min(16, scale))
        #expect(cold.first?.chunk == target)
        #expect((cold.first?.cosineSimilarity ?? 0) > 0.999)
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
