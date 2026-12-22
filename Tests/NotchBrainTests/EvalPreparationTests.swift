import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import NotchBrain

/// The eval's index preparation (`NOTCHBRAIN_EVAL_PREPARE`) on synthetic data:
/// re-chunking from stored text, the embedding backfill with a stub model,
/// the prepared-cache key, and the guarantee that the snapshot is never touched.
final class EvalPreparationTests: XCTestCase {
    private static let embeddingModel = "test-embed"
    private var temporaryDirectories = [URL]()

    override func tearDown() {
        for directory in temporaryDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        temporaryDirectories = []
        super.tearDown()
    }

    // MARK: Options and cache key

    func testOptionsParseStepsBudgetAndCacheAndRejectTypos() throws {
        XCTAssertEqual(try EvalPreparationOptions.parse(environment: [:]), .none)
        let both = try EvalPreparationOptions.parse(environment: [
            "NOTCHBRAIN_EVAL_PREPARE": " embed , rechunk,embed",
            "NOTCHBRAIN_EVAL_PREPARE_BUDGET_MIN": "1.5",
            "NOTCHBRAIN_EVAL_PREPARED_CACHE": "1",
        ])
        XCTAssertEqual(both.steps, [.rechunk, .embed], "Run order, no duplicates.")
        XCTAssertEqual(both.budget, .seconds(90))
        XCTAssertTrue(both.usesCache)
        let rechunkOnly = try EvalPreparationOptions.parse(environment: ["NOTCHBRAIN_EVAL_PREPARE": "rechunk"])
        XCTAssertEqual(rechunkOnly.steps, [.rechunk])
        XCTAssertEqual(rechunkOnly.budget, .seconds(30 * 60))
        XCTAssertFalse(rechunkOnly.usesCache)

        for environment in [
            ["NOTCHBRAIN_EVAL_PREPARE": "rechunk,embedd"],
            ["NOTCHBRAIN_EVAL_PREPARE_BUDGET_MIN": "0"],
            ["NOTCHBRAIN_EVAL_PREPARE_BUDGET_MIN": "soon"],
            ["NOTCHBRAIN_EVAL_PREPARED_CACHE": "maybe"],
        ] {
            XCTAssertThrowsError(try EvalPreparationOptions.parse(environment: environment), "\(environment)")
        }
    }

    func testCacheKeyChangesWithTheIndexIdentifierChunkerSchemaStepsAndSource() {
        let key = EvalPreparedCacheKey.current(
            embeddingModel: Self.embeddingModel,
            steps: [.rechunk, .embed],
            sourceFingerprint: "db:1:2"
        )
        XCTAssertEqual(key.schemaVersion, NotchBrainDatabase.currentSchemaVersion)
        XCTAssertEqual(key.chunkerVersion, DocumentChunker.version)
        XCTAssertEqual(key.indexIdentifier, EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel))
        XCTAssertTrue(key.material.contains("schema=\(NotchBrainDatabase.currentSchemaVersion)"))
        XCTAssertTrue(key.material.contains("chunker=\(DocumentChunker.version)"))
        XCTAssertTrue(key.material.contains("embedding=\(key.indexIdentifier)"))
        XCTAssertEqual(key.digest.count, 12)
        XCTAssertEqual(key.directoryName(snapshotName: "pre upgrade"), "pre_upgrade-prepared-\(key.digest)")
        XCTAssertEqual(
            key.digest,
            EvalPreparedCacheKey.current(
                embeddingModel: Self.embeddingModel,
                steps: [.rechunk, .embed],
                sourceFingerprint: "db:1:2"
            ).digest,
            "The key is stable."
        )

        let variants = [
            // Another embedding model, prefix, dimension, header or format
            // is another identifier.
            EvalPreparedCacheKey.current(embeddingModel: "other-embed", steps: [.rechunk, .embed], sourceFingerprint: "db:1:2"),
            EvalPreparedCacheKey(
                schemaVersion: key.schemaVersion, chunkerVersion: key.chunkerVersion,
                indexIdentifier: key.indexIdentifier + "|format:f32le-unit-v2",
                steps: key.steps, sourceFingerprint: key.sourceFingerprint
            ),
            EvalPreparedCacheKey(
                schemaVersion: key.schemaVersion, chunkerVersion: key.chunkerVersion + 1,
                indexIdentifier: key.indexIdentifier, steps: key.steps, sourceFingerprint: key.sourceFingerprint
            ),
            EvalPreparedCacheKey(
                schemaVersion: key.schemaVersion + 1, chunkerVersion: key.chunkerVersion,
                indexIdentifier: key.indexIdentifier, steps: key.steps, sourceFingerprint: key.sourceFingerprint
            ),
            EvalPreparedCacheKey.current(embeddingModel: Self.embeddingModel, steps: [.rechunk], sourceFingerprint: "db:1:2"),
            EvalPreparedCacheKey.current(embeddingModel: Self.embeddingModel, steps: [.rechunk, .embed], sourceFingerprint: "db:1:3"),
        ]
        for variant in variants {
            XCTAssertNotEqual(variant.digest, key.digest, variant.material)
        }
    }

    // MARK: Steps

    func testRechunkSplitsAnOutdatedDocumentAgainFromItsStoredText() async throws {
        let fixture = try await outdatedDataDirectory()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()
        let outdatedBefore = try await database.sourceIDsWithOutdatedChunks()
        XCTAssertEqual(outdatedBefore, [fixture.notesSourceID])
        XCTAssertEqual(try chunkStarts(of: fixture.longDocumentID, in: fixture.databaseURL), fixture.legacyStarts)

        let outcome = try await preparer(database: database, databaseURL: fixture.databaseURL).rechunk()

        XCTAssertEqual(outcome.sources, 1)
        XCTAssertEqual(outcome.documents, 1)
        XCTAssertEqual(outcome.unverifiedSources, 0)
        let expected = DocumentChunker().chunks(for: fixture.longDocument)
        XCTAssertGreaterThan(expected.count, 1)
        let starts = try chunkStarts(of: fixture.longDocumentID, in: fixture.databaseURL)
        XCTAssertEqual(starts, expected.map(\.startOffset))
        XCTAssertNotEqual(starts, fixture.legacyStarts, "The chunk boundaries changed.")
        XCTAssertEqual(
            Set(try strings("SELECT id FROM chunks WHERE document_id = '\(fixture.longDocumentID.uuidString)'", in: fixture.databaseURL)),
            Set(expected.map(\.id.uuidString))
        )
        let outdatedAfter = try await database.sourceIDsWithOutdatedChunks()
        XCTAssertTrue(outdatedAfter.isEmpty)
        let verified = try await database.verifiedIndexHealth(sourceID: fixture.notesSourceID)
        let health = try XCTUnwrap(verified, "The source stays verified and searchable.")
        XCTAssertEqual(outcome.chunksAfter, health.chunkCount)
        let tail = try await database.searchChunks(matching: "TAILMARKER88")
        XCTAssertEqual(tail.count, 1)

        let again = try await preparer(database: database, databaseURL: fixture.databaseURL).rechunk()
        XCTAssertEqual(again, EvalRechunkOutcome(), "Nothing is outdated any more.")
    }

    func testEmbedWithAStubModelReachesFullCoverage() async throws {
        let fixture = try await outdatedDataDirectory()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel)
        let before = EvalConnectorCoverage.total(
            try await EvalIndexPreparer.coverage(database: database, indexIdentifier: identifier)
        )
        XCTAssertEqual(before.embeddedChunks, 0)
        XCTAssertGreaterThan(before.liveChunks, 2)
        let lines = LogLines()

        let outcome = try await preparer(
            database: database,
            databaseURL: fixture.databaseURL,
            provider: ScriptedEvalProvider(answers: [:], embeddingModels: [Self.embeddingModel]),
            log: { lines.append($0) }
        ).embed()

        XCTAssertEqual(outcome.stopReason, .complete)
        XCTAssertEqual(outcome.embeddedChunks, before.liveChunks)
        let coverage = try await EvalIndexPreparer.coverage(database: database, indexIdentifier: identifier)
        XCTAssertEqual(coverage.map(\.connector), ["appleMail", "appleNotes"])
        for row in coverage {
            XCTAssertEqual(row.embeddedChunks, row.liveChunks, row.connector)
            XCTAssertEqual(row.pendingChunks, 0)
        }
        XCTAssertTrue(lines.all.contains { $0.contains("stopped (complete)") })
        XCTAssertFalse(lines.all.contains { $0.contains("Planning") || $0.contains("NOTESQUARTZ417") })
    }

    func testEmbedStopsWhenTheBudgetRunsOut() async throws {
        let fixture = try await outdatedDataDirectory()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel)

        let outcome = try await preparer(
            database: database,
            databaseURL: fixture.databaseURL,
            provider: ScriptedEvalProvider(
                answers: [:],
                embeddingDelay: .seconds(2),
                embeddingModels: [Self.embeddingModel]
            ),
            options: EvalPreparationOptions(steps: [.embed], budget: .milliseconds(300))
        ).embed()

        XCTAssertEqual(outcome.stopReason, .budget)
        let total = EvalConnectorCoverage.total(
            try await EvalIndexPreparer.coverage(database: database, indexIdentifier: identifier)
        )
        XCTAssertLessThan(total.embeddedChunks, total.liveChunks)
        XCTAssertEqual(outcome.embeddedChunks, total.embeddedChunks)
    }

    func testEmbedStopsAsStalledWhenTheBackfillCannotProgressWithinTheBudget() async throws {
        let fixture = try await outdatedDataDirectory()
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        try await database.migrate()

        // The model is missing: the backfill fails the job at once and
        // leaves embedding alone for its 240 s cooldown, past the budget.
        let outcome = try await preparer(
            database: database,
            databaseURL: fixture.databaseURL,
            provider: MissingEmbeddingModelProvider(),
            options: EvalPreparationOptions(steps: [.embed], budget: .seconds(20))
        ).embed()

        XCTAssertEqual(outcome.stopReason, .stalled)
        XCTAssertEqual(outcome.embeddedChunks, 0)
        XCTAssertLessThan(outcome.elapsedSeconds, 20, "A stalled backfill does not wait out the budget.")
    }

    // MARK: End to end

    func testPreparedEvalMeasuresTheUpgradedCopyCachesItAndNeverTouchesTheSnapshot() async throws {
        let fixture = try await outdatedDataDirectory()
        let snapshotDigests = try digests(of: fixture.directory)
        let workspace = try temporaryDirectory("workspace")
        let cacheRoot = workspace.appendingPathComponent("snapshots", isDirectory: true)
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try JSONEncoder().encode([
            EvalQuestion(
                id: "notes-owner",
                question: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: ["Nila Quill"], category: .lookup
            ),
            EvalQuestion(
                id: "public-kubernetes", question: "What is Kubernetes?",
                connector: "", expectedItemTitle: "",
                expectedFacts: ["orchestrates containers"], category: .public
            ),
        ]).write(to: questionsFile)
        let provider = ScriptedEvalProvider(
            answers: [
                "AUDITNOTES417": "The decision owner is Nila Quill. [S1]",
                "Kubernetes": "Kubernetes orchestrates containers.",
            ],
            embeddingModels: [Self.embeddingModel]
        )
        let lines = LogLines()
        var configuration = RealDataEvalConfiguration(
            dataDirectory: fixture.directory,
            questionsFile: questionsFile,
            resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true),
            chatModel: "qwen3:8b",
            embeddingModel: Self.embeddingModel,
            revision: "test123",
            questionTimeout: .seconds(20),
            workRoot: workspace
        )
        configuration.preparation = EvalPreparationOptions(steps: [.rechunk, .embed], usesCache: true)
        configuration.preparedCacheRoot = cacheRoot
        configuration.log = { lines.append($0) }

        let first = try await RealDataEvalRunner(configuration: configuration, provider: provider).run()

        let preparation = first.report.preparation
        XCTAssertEqual(preparation.steps, [.rechunk, .embed])
        XCTAssertFalse(preparation.cacheReused)
        let key = EvalPreparedCacheKey.current(
            embeddingModel: Self.embeddingModel,
            steps: [.rechunk, .embed],
            sourceFingerprint: EvalPreparedCacheKey.sourceFingerprint(of: fixture.directory)
        )
        XCTAssertEqual(preparation.cacheKey, key.digest)
        XCTAssertEqual(preparation.indexIdentifier, key.indexIdentifier)
        XCTAssertEqual(preparation.rechunk?.documents, 1)
        XCTAssertEqual(preparation.embed?.stopReason, .complete)
        XCTAssertEqual(preparation.coverage.map(\.connector), ["appleMail", "appleNotes"])
        XCTAssertTrue(preparation.coverage.allSatisfy { $0.embeddedChunks == $0.liveChunks && $0.liveChunks > 0 })

        let scores = Dictionary(uniqueKeysWithValues: first.report.questions.map { ($0.id, $0) })
        let owner = try XCTUnwrap(scores["notes-owner"])
        XCTAssertTrue(owner.answerCorrect)
        XCTAssertEqual(owner.semantic, true, "Vector search contributed candidates on the prepared copy.")
        let semanticSearch = try XCTUnwrap(owner.semanticSearch)
        XCTAssertGreaterThan(semanticSearch.matches, 0)
        XCTAssertGreaterThanOrEqual(semanticSearch.searched, 1)
        XCTAssertEqual(semanticSearch.pending, 0)
        XCTAssertEqual(semanticSearch.skipped, 0)
        XCTAssertFalse(semanticSearch.failed)
        let overall = try XCTUnwrap(first.report.summary.first)
        XCTAssertEqual(overall.semantic.hits, 1)

        // Results: the new columns are last; identifiers and counts only.
        let markdown = try String(contentsOf: first.markdownURL, encoding: .utf8)
        let json = try String(contentsOf: first.jsonURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains("| Fallback | Leak failures | Semantic |"))
        XCTAssertTrue(markdown.contains("- Prepared cache: \(key.digest) (created)"))
        XCTAssertTrue(markdown.contains("| appleNotes | 1 |"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let recorded = try XCTUnwrap(object["preparation"] as? [String: Any])
        XCTAssertEqual(recorded["cacheKey"] as? String, key.digest)
        XCTAssertEqual(recorded["steps"] as? [String], ["rechunk", "embed"])
        XCTAssertNotNil(recorded["coverage"] as? [[String: Any]])
        for content in [
            "Quartz decision", "Planning", "Nila Quill", "AUDITNOTES417", "NOTESQUARTZ417",
            "TAILMARKER88", "orchestrates", "Kubernetes?",
        ] {
            XCTAssertFalse((markdown + json).contains(content), "Results must not contain document or answer text.")
            XCTAssertFalse(lines.all.contains { $0.contains(content) }, "Progress lines are counts only.")
        }

        // The prepared copy is cached under its key, upgraded.
        let cached = cacheRoot.appendingPathComponent(key.directoryName(snapshotName: fixture.directory.lastPathComponent))
        let cachedDatabase = cached.appendingPathComponent("macbrain.sqlite")
        XCTAssertEqual(
            try chunkStarts(of: fixture.longDocumentID, in: cachedDatabase),
            DocumentChunker().chunks(for: fixture.longDocument).map(\.startOffset)
        )
        XCTAssertEqual(
            try strings("SELECT COUNT(*) FROM documents WHERE chunker_version != \(DocumentChunker.version)", in: cachedDatabase),
            ["0"]
        )
        XCTAssertEqual(
            try strings("SELECT COUNT(*) FROM chunks c LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = '\(key.indexIdentifier)' WHERE e.chunk_id IS NULL", in: cachedDatabase),
            ["0"]
        )
        let manifest = try XCTUnwrap(EvalPreparedCache(key: key, root: cacheRoot, snapshotName: fixture.directory.lastPathComponent).manifest)
        XCTAssertEqual(manifest.key, key)
        XCTAssertTrue(manifest.complete)
        let permissions = try FileManager.default.attributesOfItem(atPath: cached.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)

        // A second run starts from the cache: nothing left to do.
        let embeddedBefore = provider.embeddedInputCount
        let second = try await RealDataEvalRunner(configuration: configuration, provider: provider).run()
        XCTAssertTrue(second.report.preparation.cacheReused)
        XCTAssertEqual(second.report.preparation.cacheKey, key.digest)
        XCTAssertEqual(second.report.preparation.rechunk, EvalRechunkOutcome())
        XCTAssertEqual(second.report.preparation.embed?.embeddedChunks, 0)
        XCTAssertEqual(second.report.preparation.coverage, preparation.coverage)
        XCTAssertLessThanOrEqual(
            provider.embeddedInputCount - embeddedBefore, 2,
            "At most the two questions were embedded; no chunk was embedded again."
        )
        XCTAssertEqual(second.report.questions.first { $0.id == "notes-owner" }?.semantic, true)

        // Another embedding identifier is another cache entry.
        var otherModel = RealDataEvalConfiguration(
            dataDirectory: configuration.dataDirectory,
            questionsFile: configuration.questionsFile,
            resultsDirectory: configuration.resultsDirectory,
            chatModel: configuration.chatModel,
            embeddingModel: "other-embed",
            revision: configuration.revision,
            questionTimeout: configuration.questionTimeout,
            workRoot: configuration.workRoot
        )
        otherModel.preparation = configuration.preparation
        otherModel.preparedCacheRoot = cacheRoot
        otherModel.log = { _ in }
        let otherProvider = ScriptedEvalProvider(
            answers: ["AUDITNOTES417": "The decision owner is Nila Quill. [S1]"],
            embeddingModels: ["other-embed"]
        )
        let third = try await RealDataEvalRunner(configuration: otherModel, provider: otherProvider).run()
        XCTAssertFalse(third.report.preparation.cacheReused)
        XCTAssertNotEqual(third.report.preparation.cacheKey, key.digest)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: cacheRoot.path).filter { !$0.hasPrefix(".") }.count,
            2
        )

        XCTAssertEqual(try digests(of: fixture.directory), snapshotDigests, "The snapshot must stay byte-identical.")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: workspace.path).filter { $0.hasPrefix(EvalWorkDirectory.prefix) },
            [],
            "The working copies are removed."
        )
    }

    func testUnpreparedRunRecordsNoStepsAndKeepsTheExistingColumns() async throws {
        let fixture = try await outdatedDataDirectory()
        let snapshotDigests = try digests(of: fixture.directory)
        let workspace = try temporaryDirectory("unprepared")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try JSONEncoder().encode([
            EvalQuestion(
                id: "notes-owner",
                question: "Use my Apple Notes only. Who is the decision owner for AUDITNOTES417?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: ["Nila Quill"], category: .lookup
            ),
        ]).write(to: questionsFile)
        var configuration = RealDataEvalConfiguration(
            dataDirectory: fixture.directory,
            questionsFile: questionsFile,
            resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true),
            chatModel: "qwen3:8b",
            embeddingModel: Self.embeddingModel,
            revision: "test123",
            questionTimeout: .seconds(20),
            workRoot: workspace
        )
        // The cache is ignored without steps.
        configuration.preparation = EvalPreparationOptions(usesCache: true)
        configuration.preparedCacheRoot = workspace.appendingPathComponent("snapshots", isDirectory: true)

        let result = try await RealDataEvalRunner(
            configuration: configuration,
            provider: ScriptedEvalProvider(answers: ["AUDITNOTES417": "The decision owner is Nila Quill. [S1]"])
        ).run()

        let preparation = result.report.preparation
        XCTAssertEqual(preparation.steps, [])
        XCTAssertNil(preparation.cacheKey)
        XCTAssertNil(preparation.rechunk)
        XCTAssertNil(preparation.embed)
        XCTAssertTrue(preparation.coverage.allSatisfy { $0.embeddedChunks == 0 }, "Nothing was embedded.")
        let owner = try XCTUnwrap(result.report.questions.first)
        XCTAssertEqual(owner.semantic, false, "The semantic step ran but found no vectors.")
        XCTAssertEqual(owner.semanticSearch?.matches, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("snapshots").path))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: result.jsonURL)) as? [String: Any])
        let recorded = try XCTUnwrap(object["preparation"] as? [String: Any])
        XCTAssertEqual(recorded["steps"] as? [String], [])
        XCTAssertTrue(recorded["cacheKey"] is NSNull)
        XCTAssertEqual(try digests(of: fixture.directory), snapshotDigests)
    }

    func testEmbedWithoutTheEmbeddingModelInstalledSkips() async throws {
        let fixture = try await outdatedDataDirectory()
        let workspace = try temporaryDirectory("missing-model")
        let questionsFile = workspace.appendingPathComponent("questions.local.json")
        try JSONEncoder().encode([
            EvalQuestion(
                id: "notes-owner", question: "Who is the decision owner for AUDITNOTES417?",
                connector: "appleNotes", expectedItemTitle: "quartz",
                expectedFacts: ["Nila Quill"], category: .lookup
            ),
        ]).write(to: questionsFile)
        var configuration = RealDataEvalConfiguration(
            dataDirectory: fixture.directory,
            questionsFile: questionsFile,
            resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true),
            chatModel: "qwen3:8b",
            embeddingModel: Self.embeddingModel,
            revision: "test123",
            workRoot: workspace
        )
        configuration.preparation = EvalPreparationOptions(steps: [.embed])

        do {
            _ = try await RealDataEvalRunner(
                configuration: configuration,
                provider: ScriptedEvalProvider(answers: [:])
            ).run()
            XCTFail("Expected a skip.")
        } catch let skip as RealDataEvalSkip {
            XCTAssertTrue(skip.description.contains("is not installed"), skip.description)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("results").path))
    }

    // MARK: Fixture

    private struct OutdatedDataDirectory {
        let directory: URL
        let databaseURL: URL
        let notesSourceID: UUID
        let longDocumentID: UUID
        let longDocument: StoredDocument
        /// Start offsets of the fixed 1,200-unit windows the document was
        /// split into by chunker version 1.
        let legacyStarts: [Int]
    }

    /// A data directory laid out like `Application Support/MacBrain` holding
    /// verified Notes and Mail sources, where one long note is still split
    /// into the fixed windows of chunker version 1 and nothing is embedded.
    private func outdatedDataDirectory() async throws -> OutdatedDataDirectory {
        let directory = try temporaryDirectory("data")
        let databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        let notesID: UUID
        let longDocumentID: UUID
        do {
            let database = try NotchBrainDatabase(url: databaseURL)
            let repository = LocalSourceRepository(
                fileURL: directory.appendingPathComponent("local-sources.json"),
                database: database
            )
            try await repository.bootstrap()
            var sourceIDs = [SourceConnectorKind: UUID]()
            for kind in [SourceConnectorKind.appleNotes, .appleMail] {
                let fixture = ConnectorAdversarialMatrix.fixture(for: kind)
                let record = ConnectorRecord(
                    kind: kind,
                    displayName: fixture.displayName,
                    configuration: .init(initialSyncCompleted: true),
                    status: .ready,
                    lastSuccessfulSync: .now
                )
                var documents = [
                    fixture.document(connectorID: record.id, marker: fixture.currentMarker, rootDirectory: directory),
                ]
                if kind == .appleNotes {
                    let paragraphs = (1...40).map { "Paragraph \($0) records one decision from the planning review." }
                    documents.append(ConnectorDocument(
                        connectorID: record.id,
                        externalID: "planning-review",
                        title: "Planning review",
                        text: paragraphs.joined(separator: "\n\n") + "\n\nTAILMARKER88 closes the review.",
                        sourceLabel: "Apple Notes",
                        createdAt: Date(timeIntervalSince1970: 2_200_000_000),
                        modifiedAt: Date(timeIntervalSince1970: 2_240_000_000),
                        metadata: [:]
                    ))
                }
                _ = try await repository.commitSourceGeneration(record: record, documents: documents)
                sourceIDs[kind] = record.id
            }
            notesID = try XCTUnwrap(sourceIDs[.appleNotes])
            let notes = try await database.documents(sourceID: notesID)
            let long = try XCTUnwrap(notes.first { $0.externalID == "planning-review" })
            longDocumentID = long.id
        }

        // Chunker version 1: fixed 1,200-unit windows overlapping by 160,
        // indexed in the current keyword index with the same columns.
        let stored = try await NotchBrainDatabase(url: databaseURL).document(id: longDocumentID)
        let document = try XCTUnwrap(stored)
        let text = Array(document.text.utf16)
        var windows = [(id: String, start: Int, end: Int)]()
        var start = 0
        while start < text.count {
            let end = min(start + 1_200, text.count)
            windows.append((UUID().uuidString, start, end))
            guard end < text.count else { break }
            start = end - 160
        }
        var statements = [
            "DELETE FROM chunks_fts WHERE chunk_id IN (SELECT id FROM chunks WHERE document_id = '\(longDocumentID.uuidString)')",
            "DELETE FROM chunks WHERE document_id = '\(longDocumentID.uuidString)'",
        ]
        for window in windows {
            let body = String(decoding: text[window.start..<window.end], as: UTF16.self)
            statements.append(
                "INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, is_deleted) VALUES ('\(window.id)', '\(longDocumentID.uuidString)', '\(notesID.uuidString)', '\(body)', \(window.start), \(window.end), 0)"
            )
            statements.append(
                "INSERT INTO chunks_fts(chunk_id, title, body, meta) VALUES ('\(window.id)', 'Planning review', '\(body)', '')"
            )
        }
        statements += [
            "UPDATE documents SET chunker_version = 1 WHERE id = '\(longDocumentID.uuidString)'",
            "UPDATE source_index_state SET chunk_count = (SELECT COUNT(*) FROM chunks WHERE source_id = '\(notesID.uuidString)') WHERE source_id = '\(notesID.uuidString)'",
            "PRAGMA wal_checkpoint(TRUNCATE)",
        ]
        try execute(statements, in: databaseURL)
        XCTAssertNotEqual(
            windows.map(\.start),
            DocumentChunker().chunks(for: document).map(\.startOffset),
            "The fixture must split differently from the current chunker."
        )
        return OutdatedDataDirectory(
            directory: directory,
            databaseURL: databaseURL,
            notesSourceID: notesID,
            longDocumentID: longDocumentID,
            longDocument: document,
            legacyStarts: windows.map(\.start)
        )
    }

    private func preparer(
        database: NotchBrainDatabase,
        databaseURL: URL,
        provider: any InferenceProvider = ScriptedEvalProvider(answers: [:], embeddingModels: [EvalPreparationTests.embeddingModel]),
        options: EvalPreparationOptions = EvalPreparationOptions(steps: [.rechunk, .embed]),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> EvalIndexPreparer {
        EvalIndexPreparer(
            database: database,
            databaseURL: databaseURL,
            provider: provider,
            embeddingModel: Self.embeddingModel,
            options: options,
            log: log
        )
    }

    private func chunkStarts(of documentID: UUID, in databaseURL: URL) throws -> [Int] {
        try strings(
            "SELECT start_offset FROM chunks WHERE document_id = '\(documentID.uuidString)' ORDER BY start_offset",
            in: databaseURL
        ).compactMap { Int($0) }
    }

    private func strings(_ sql: String, in databaseURL: URL) throws -> [String] {
        try withConnection(databaseURL) { handle in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
                throw EvalIndexQueries.QueryError(description: String(cString: sqlite3_errmsg(handle)))
            }
            var values = [String]()
            while sqlite3_step(statement) == SQLITE_ROW {
                values.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            }
            return values
        }
    }

    private func execute(_ statements: [String], in databaseURL: URL) throws {
        try withConnection(databaseURL) { handle in
            for sql in statements {
                guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
                    throw EvalIndexQueries.QueryError(description: String(cString: sqlite3_errmsg(handle)))
                }
            }
        }
    }

    private func withConnection<Result>(_ databaseURL: URL, _ body: (OpaquePointer) throws -> Result) throws -> Result {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            throw EvalIndexQueries.QueryError(description: "could not open the fixture database")
        }
        sqlite3_busy_timeout(handle, 5_000)
        return try body(handle)
    }

    private func temporaryDirectory(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-eval-prepare-\(name)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    /// SHA-256 of every file in the directory, by name.
    private func digests(of directory: URL) throws -> [String: String] {
        var digests = [String: String]()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            digests[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return digests
    }
}

/// An Ollama without the embedding model: every embed request is a 404.
private struct MissingEmbeddingModelProvider: InferenceProvider {
    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        throw OllamaClientError.server(status: 404, message: "model not found")
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// Collects log lines from any task.
private final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines = [String]()

    var all: [String] { lock.withLock { lines } }

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
    }
}
