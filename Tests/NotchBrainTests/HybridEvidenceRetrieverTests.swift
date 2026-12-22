import XCTest
@testable import NotchBrain

final class HybridEvidenceRetrieverTests: XCTestCase {
    func testHybridSearchFusesExactAndSemanticEvidenceWithCitationMetadata() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let source = StoredSource(kind: "folder", displayName: "Product")
        let lexical = try await insert(
            database, source: source,
            title: "Launch decision",
            text: "The launch checklist requires citation validation before release.",
            path: "/tmp/product/launch.md",
            vector: [1, 0]
        )
        let semantic = try await insert(
            database, source: source,
            title: "Grounding policy",
            text: "Answers must be supported by local evidence.",
            path: "/tmp/product/grounding.md",
            vector: [0, 1]
        )
        let retriever = HybridEvidenceRetriever(
            database: database,
            provider: FixedEmbeddingProvider(vector: [0, 1]),
            embeddingModel: "test-embed"
        )

        let result = try await retriever.search("citation validation", limit: 4)

        XCTAssertEqual(result.evidence.first?.chunkID, lexical.id)
        XCTAssertTrue(result.evidence.contains { $0.chunkID == semantic.id })
        XCTAssertEqual(result.evidence.first?.citationID, "S1")
        XCTAssertEqual(result.evidence.first?.sourceType, "folder")
        XCTAssertEqual(result.evidence.first?.sourcePath, "/tmp/product/launch.md")
        XCTAssertEqual(result.evidence.first?.startOffset, 0)
        XCTAssertFalse(result.isLowConfidence)
        XCTAssertEqual(result.semanticSearch, VectorSearchSummary(matchCount: 2, searchedSourceCount: 1))
    }

    /// A semantic step that cannot run is reported as failed, not as "no
    /// match", and keyword evidence still comes back.
    func testFailedSemanticStepIsReportedAndKeywordEvidenceStands() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let source = StoredSource(kind: "folder", displayName: "Product")
        let lexical = try await insert(
            database, source: source, title: "Launch", text: "The launch checklist is ready.", path: "/tmp/launch.md", vector: [1, 0]
        )

        for provider in [FixedEmbeddingProvider(vector: [0, 0]), FixedEmbeddingProvider(vector: [.nan, 1])] {
            let result = try await HybridEvidenceRetriever(database: database, provider: provider, embeddingModel: "test-embed")
                .search("launch checklist", limit: 4)
            XCTAssertEqual(result.semanticSearch, .failed)
            XCTAssertEqual(result.evidence.map(\.chunkID), [lexical.id])
        }
        let withoutProvider = try await HybridEvidenceRetriever(database: database, embeddingModel: "test-embed")
            .search("launch checklist", limit: 4)
        XCTAssertEqual(withoutProvider.semanticSearch, .failed)
        let lexicalOnly = try await HybridEvidenceRetriever(database: database).searchLexical("launch", limit: 4)
        XCTAssertNil(lexicalOnly.semanticSearch)
    }

    func testOneConnectedSourceCanFillEverySlotWithDifferentDocuments() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let notes = StoredSource(kind: "notes", displayName: "Notes")
        var chunks = [StoredChunk]()
        for index in 1...5 {
            chunks.append(try await insert(
                database, source: notes,
                title: "Roadmap note \(index)",
                text: "Roadmap item \(index) ships in quarter \(index).",
                path: "/tmp/roadmap-\(index).md",
                vector: [1, 0]
            ))
        }
        let retriever = HybridEvidenceRetriever(
            database: database,
            provider: FixedEmbeddingProvider(vector: [1, 0]),
            embeddingModel: "test-embed"
        )

        let result = try await retriever.search("roadmap", limit: 6)

        XCTAssertEqual(
            Set(result.evidence.map(\.chunkID)), Set(chunks.map(\.id)),
            "Five documents of one connected source are five pieces of evidence, not two."
        )
        XCTAssertEqual(result.evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5"])
    }

    func testOneDocumentContributesAtMostItsCapOfChunks() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let folder = StoredSource(kind: "folder", displayName: "Docs")
        let handbook = try await insert(
            database, source: folder,
            title: "Handbook",
            chunkTexts: (1...4).map { "Roadmap chapter \($0) of the handbook. " + String(repeating: "roadmap ", count: 30) },
            path: "/tmp/handbook.md"
        )
        let memo = try await insert(
            database, source: folder,
            title: "Memo", text: "The roadmap memo names the owner.",
            path: "/tmp/memo.md", vector: [1, 0]
        )
        let handbookChunkIDs = Set(handbook.map(\.id))

        let byDefault = try await HybridEvidenceRetriever(database: database)
            .searchLexical("roadmap", limit: 6)
        let single = try await HybridEvidenceRetriever(
            database: database,
            configuration: .init(maximumEvidencePerDocument: 1)
        ).searchLexical("roadmap", limit: 6)

        XCTAssertEqual(RetrievalConfiguration().maximumEvidencePerDocument, 2)
        XCTAssertEqual(byDefault.evidence.filter { handbookChunkIDs.contains($0.chunkID) }.count, 2)
        XCTAssertTrue(byDefault.evidence.contains { $0.chunkID == memo.id })
        XCTAssertEqual(single.evidence.filter { handbookChunkIDs.contains($0.chunkID) }.count, 1)
        XCTAssertTrue(single.evidence.contains { $0.chunkID == memo.id })
        XCTAssertEqual(
            byDefault.rankedCandidates.filter { handbookChunkIDs.contains($0.chunkID) }.count, 4,
            "The trace still lists every ranked chunk, capped or not."
        )
    }

    func testChunkReachesTheModelWholeWithItsMetadata() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let mail = StoredSource(kind: SourceConnectorKind.appleMail.rawValue, displayName: "Inbox")
        let ending = "The warranty ends on 9 March."
        let opening = "Warranty terms for the dishwasher. "
        let text = opening
            + String(repeating: "x", count: 1_200 - opening.count - ending.count - 1)
            + " " + ending
        let chunk = try await insert(
            database, source: mail,
            title: "Dishwasher warranty", text: text,
            path: "message-1", vector: [1, 0],
            metadata: ["sender": "Dana Park", "sentDate": "2026-03-01T10:00:00Z"]
        )

        let result = try await HybridEvidenceRetriever(database: database)
            .searchLexical("dishwasher warranty", limit: 6)

        let evidence = try XCTUnwrap(result.evidence.first)
        XCTAssertEqual(text.count, 1_200)
        XCTAssertEqual(evidence.excerpt, text, "A 1,200-character chunk is not cut to 1,000.")
        XCTAssertTrue(evidence.excerpt.hasSuffix(ending))
        XCTAssertEqual(evidence.endOffset, chunk.endOffset)
        XCTAssertEqual(evidence.metadata["sender"], "Dana Park")
        XCTAssertEqual(evidence.metadata["sentDate"], "2026-03-01T10:00:00Z")
    }

    func testChunkThatDoesNotFitTheBudgetGivesWayToOneThatDoes() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let folder = StoredSource(kind: "folder", displayName: "Docs")
        var texts = [UUID: String]()
        for index in 1...3 {
            let text = "Roadmap part \(index). " + String(repeating: "roadmap ", count: 148) + "end"
            let chunk = try await insert(
                database, source: folder, title: "Long \(index)", text: text,
                path: "/tmp/long-\(index).md", vector: [1, 0]
            )
            texts[chunk.id] = text
        }
        let shortText = "The roadmap owner is Nila."
        let short = try await insert(
            database, source: folder, title: "Short", text: shortText,
            path: "/tmp/short.md", vector: [1, 0]
        )
        texts[short.id] = shortText
        let retriever = HybridEvidenceRetriever(
            database: database,
            configuration: .init(contextCharacterBudget: 2_500)
        )

        let result = try await retriever.searchLexical("roadmap", limit: 6)

        XCTAssertEqual(result.evidence.count, 3, "Two long chunks and the short one fit 2,500 characters.")
        XCTAssertTrue(result.evidence.contains { $0.chunkID == short.id })
        XCTAssertLessThanOrEqual(result.evidence.reduce(0) { $0 + $1.excerpt.count }, 2_500)
        for evidence in result.evidence {
            XCTAssertEqual(evidence.excerpt, texts[evidence.chunkID], "Evidence is a whole chunk, never a part of one.")
        }
    }

    func testChunkLongerThanTheWholeBudgetIsCutToIt() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let primary = StoredSource(kind: "folder", displayName: "Primary")
        _ = try await insert(database, source: primary, title: "One", text: String(repeating: "roadmap ", count: 80), path: "/tmp/one.md", vector: [1, 0])
        _ = try await insert(database, source: primary, title: "Two", text: String(repeating: "roadmap ", count: 80), path: "/tmp/two.md", vector: [0.9, 0.1])
        let retriever = HybridEvidenceRetriever(
            database: database,
            provider: FixedEmbeddingProvider(vector: [1, 0]),
            embeddingModel: "test-embed",
            configuration: .init(contextCharacterBudget: 130)
        )

        let result = try await retriever.search("roadmap", limit: 5)

        XCTAssertEqual(result.evidence.count, 1)
        XCTAssertLessThanOrEqual(result.evidence.reduce(0) { $0 + $1.excerpt.count }, 130)
    }

    func testSourceScopeConstrainsLexicalSemanticAndGraphCandidates() async throws {
        let database = try NotchBrainDatabase(url: try temporaryDatabaseURL())
        let allowedSource = StoredSource(kind: SourceConnectorKind.appleMail.rawValue, displayName: "Allowed Mail")
        let blockedSource = StoredSource(kind: SourceConnectorKind.appleNotes.rawValue, displayName: "Blocked Notes")
        let allowedChunk = try await insert(
            database,
            source: allowedSource,
            title: "Allowed ORBIT record",
            text: "ORBIT MAIL-SCOPE-ALLOWED-731",
            path: "/tmp/allowed-orbit.txt",
            vector: [0, 1]
        )
        let blockedChunk = try await insert(
            database,
            source: blockedSource,
            title: "Blocked ORBIT record",
            text: "ORBIT NOTES-SCOPE-BLOCKED-842",
            path: "/tmp/blocked-orbit.txt",
            vector: [1, 0]
        )
        let sharedEntity = GraphEntity(
            sourceID: allowedSource.id,
            type: .topic,
            name: "ORBIT",
            confidence: 1
        )
        try await database.save(graph: GraphMutation(
            entities: [sharedEntity],
            mentions: [
                GraphMention(
                    entityID: sharedEntity.id,
                    provenanceChunkID: allowedChunk.id,
                    startOffset: 0,
                    endOffset: 5,
                    confidence: 1
                ),
                GraphMention(
                    entityID: sharedEntity.id,
                    provenanceChunkID: blockedChunk.id,
                    startOffset: 0,
                    endOffset: 5,
                    confidence: 1
                ),
            ]
        ))
        let retriever = HybridEvidenceRetriever(
            database: database,
            provider: FixedEmbeddingProvider(vector: [1, 0]),
            embeddingModel: "test-embed"
        )

        let result = try await retriever.search("ORBIT", sourceIDs: [allowedSource.id])
        let graph = try await database.graphRelatedChunks(
            to: [allowedChunk.id],
            limit: 10,
            sourceIDs: [allowedSource.id]
        )

        XCTAssertFalse(result.evidence.isEmpty)
        XCTAssertTrue(result.evidence.allSatisfy { $0.sourceType == allowedSource.kind })
        XCTAssertFalse(result.evidence.contains { $0.excerpt.contains("NOTES-SCOPE-BLOCKED-842") })
        XCTAssertTrue(graph.allSatisfy { $0.sourceID == allowedSource.id })
        XCTAssertFalse(graph.contains { $0.id == blockedChunk.id })
    }

    func testCitationValidatorOnlyRendersKnownCitationIDs() {
        let evidence = [
            RetrievalEvidence(citationID: "S1", chunkID: UUID(), sourceTitle: "Plan", sourceType: "folder", sourcePath: "/tmp/plan.md", sourceDate: nil, excerpt: "Supported fact", startOffset: 0, endOffset: 14, pageNumber: nil, score: 0.9)
        ]

        let rendered = CitationValidator.renderedSources(for: "Answer [S1] but not [S99].", evidence: evidence)

        XCTAssertTrue(rendered.contains("[S1]"))
        XCTAssertFalse(rendered.contains("S99"))
        XCTAssertTrue(CitationValidator.hasOnlyKnownCitationIDs(in: "Answer [S1].", evidence: evidence))
        XCTAssertFalse(CitationValidator.hasOnlyKnownCitationIDs(in: "Answer [S99].", evidence: evidence))
    }

    func testCitationValidatorEncodesSpacesInLocalFileURLs() {
        let evidence = [
            RetrievalEvidence(
                citationID: "S1",
                chunkID: UUID(),
                sourceTitle: "Project notes",
                sourceType: "folder",
                sourcePath: "/tmp/Project Notes/launch plan.md",
                sourceDate: nil,
                excerpt: "Supported fact",
                startOffset: 0,
                endOffset: 14,
                pageNumber: nil,
                score: 0.9
            )
        ]

        let rendered = CitationValidator.renderedSources(for: evidence)
        let cards = ChatCitationCard.parse(from: rendered)

        XCTAssertEqual(cards.map(\.citationID), ["S1"])
        XCTAssertEqual(cards.first?.url?.path, "/tmp/Project Notes/launch plan.md")
    }

    private func insert(
        _ database: NotchBrainDatabase,
        source: StoredSource,
        title: String,
        text: String,
        path: String,
        vector: [Float],
        metadata: [String: String] = [:]
    ) async throws -> StoredChunk {
        try await database.save(source: source)
        let document = StoredDocument(
            sourceID: source.id, externalID: path, title: title, text: text,
            sourceLabel: source.displayName, modifiedAt: .now,
            metadata: metadata.merging(["path": path]) { current, _ in current }
        )
        let chunk = StoredChunk(documentID: document.id, sourceID: source.id, text: text, startOffset: 0, endOffset: text.utf16.count)
        try await database.replace(document: document, chunks: [chunk], embeddings: [StoredEmbedding(chunkID: chunk.id, vector: vector, indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed"))])
        return chunk
    }

    /// One document stored as several consecutive chunks.
    private func insert(
        _ database: NotchBrainDatabase,
        source: StoredSource,
        title: String,
        chunkTexts: [String],
        path: String
    ) async throws -> [StoredChunk] {
        try await database.save(source: source)
        let document = StoredDocument(
            sourceID: source.id, externalID: path, title: title, text: chunkTexts.joined(),
            sourceLabel: source.displayName, modifiedAt: .now, metadata: ["path": path]
        )
        var offset = 0
        let chunks = chunkTexts.map { text in
            defer { offset += text.utf16.count }
            return StoredChunk(
                documentID: document.id, sourceID: source.id, text: text,
                startOffset: offset, endOffset: offset + text.utf16.count
            )
        }
        try await database.replace(document: document, chunks: chunks, embeddings: [])
        return chunks
    }

    private func temporaryDatabaseURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("retrieval.sqlite")
    }
}

private struct FixedEmbeddingProvider: InferenceProvider {
    let vector: [Float]
    func status() async -> InferenceProviderStatus { .runtimeMissing }
    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { input.map { _ in .init(values: vector) } }
    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
}
