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
        let snapshot = URL(fileURLWithPath: "/tmp/eval/snapshots/pre-upgrade", isDirectory: true)
        let key = EvalPreparedCacheKey.current(
            embeddingModel: Self.embeddingModel,
            steps: [.rechunk, .embed],
            sourceFingerprint: "db:1:2",
            dataDirectory: snapshot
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
                sourceFingerprint: "db:1:2",
                dataDirectory: URL(fileURLWithPath: "/tmp/eval/snapshots/./pre-upgrade/", isDirectory: true)
            ).digest,
            "The key is stable, and the path is standardized."
        )
        XCTAssertTrue(key.material.contains("data=\(EvalPaths.standardized(snapshot))"))

        var variants = [
            // Another embedding model, prefix, dimension, header or format
            // is another identifier.
            EvalPreparedCacheKey.current(embeddingModel: "other-embed", steps: [.rechunk, .embed], sourceFingerprint: "db:1:2", dataDirectory: snapshot),
            EvalPreparedCacheKey(
                schemaVersion: key.schemaVersion, chunkerVersion: key.chunkerVersion,
                indexIdentifier: key.indexIdentifier + "|format:f32le-unit-v2",
                steps: key.steps, sourceFingerprint: key.sourceFingerprint, dataDirectory: key.dataDirectory
            ),
            EvalPreparedCacheKey(
                schemaVersion: key.schemaVersion, chunkerVersion: key.chunkerVersion + 1,
                indexIdentifier: key.indexIdentifier, steps: key.steps, sourceFingerprint: key.sourceFingerprint,
                dataDirectory: key.dataDirectory
            ),
            EvalPreparedCacheKey(
                schemaVersion: key.schemaVersion + 1, chunkerVersion: key.chunkerVersion,
                indexIdentifier: key.indexIdentifier, steps: key.steps, sourceFingerprint: key.sourceFingerprint,
                dataDirectory: key.dataDirectory
            ),
            EvalPreparedCacheKey.current(embeddingModel: Self.embeddingModel, steps: [.rechunk], sourceFingerprint: "db:1:2", dataDirectory: snapshot),
            EvalPreparedCacheKey.current(embeddingModel: Self.embeddingModel, steps: [.rechunk, .embed], sourceFingerprint: "db:1:3", dataDirectory: snapshot),
        ]
        variants.append(EvalPreparedCacheKey.current(
            embeddingModel: Self.embeddingModel, steps: [.rechunk, .embed], sourceFingerprint: "db:1:2",
            dataDirectory: URL(fileURLWithPath: "/tmp/elsewhere/pre-upgrade", isDirectory: true)
        ))
        for variant in variants {
            XCTAssertNotEqual(variant.digest, key.digest, variant.material)
        }
    }

    // MARK: Steps

    func testRechunkSplitsAnOutdatedDocumentAgainFromItsStoredText() async throws {
        let fixture = try await outdatedDataDirectory()
        let (database, repository) = try await openStore(fixture)
        let outdatedBefore = try await database.sourceIDsWithOutdatedChunks()
        XCTAssertEqual(outdatedBefore, [fixture.notesSourceID])
        XCTAssertEqual(try chunkStarts(of: fixture.longDocumentID, in: fixture.databaseURL), fixture.legacyStarts)

        let outcome = try await preparer(database: database, repository: repository, databaseURL: fixture.databaseURL).rechunk()

        XCTAssertEqual(outcome.sources, 1)
        XCTAssertEqual(outcome.documents, 1)
        XCTAssertEqual(outcome.skippedByStatusSources, 0)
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

        let again = try await preparer(database: database, repository: repository, databaseURL: fixture.databaseURL).rechunk()
        XCTAssertEqual(again, EvalRechunkOutcome(), "Nothing is outdated any more.")
    }

    func testEmbedWithAStubModelReachesFullCoverage() async throws {
        let fixture = try await outdatedDataDirectory()
        let (database, repository) = try await openStore(fixture)
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel)
        let before = EvalConnectorCoverage.total(
            try await EvalIndexPreparer.coverage(database: database, indexIdentifier: identifier)
        )
        XCTAssertEqual(before.embeddedChunks, 0)
        XCTAssertGreaterThan(before.liveChunks, 2)
        let lines = LogLines()

        let outcome = try await preparer(
            database: database,
            repository: repository,
            databaseURL: fixture.databaseURL,
            provider: ScriptedEvalProvider(answers: [:], embeddingModels: [Self.embeddingModel]),
            log: { lines.append($0) }
        ).embed()

        XCTAssertEqual(outcome.stopReason, .complete)
        XCTAssertEqual(outcome.embeddedChunks, before.liveChunks)
        let coverage = try await EvalIndexPreparer.coverage(database: database, indexIdentifier: identifier)
        XCTAssertEqual(coverage.map(\.connector), ["appleMail", "appleNotes", "messages"])
        for row in coverage {
            XCTAssertEqual(row.embeddedChunks, row.liveChunks, row.connector)
            XCTAssertEqual(row.pendingChunks, 0)
        }
        XCTAssertTrue(lines.all.contains { $0.contains("stopped (complete)") })
        XCTAssertFalse(lines.all.contains { $0.contains("Planning") || $0.contains("NOTESQUARTZ417") })
    }

    func testEmbedStopsWhenTheBudgetRunsOut() async throws {
        let fixture = try await outdatedDataDirectory()
        let (database, repository) = try await openStore(fixture)
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: Self.embeddingModel)

        let outcome = try await preparer(
            database: database,
            repository: repository,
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
        let (database, repository) = try await openStore(fixture)

        // The model is missing: the backfill fails the job at once and
        // leaves embedding alone for its 240 s cooldown, past the budget.
        let outcome = try await preparer(
            database: database,
            repository: repository,
            databaseURL: fixture.databaseURL,
            provider: MissingEmbeddingModelProvider(),
            options: EvalPreparationOptions(steps: [.embed], budget: .seconds(20))
        ).embed()

        XCTAssertEqual(outcome.stopReason, .stalled)
        XCTAssertEqual(outcome.embeddedChunks, 0)
        XCTAssertLessThan(outcome.elapsedSeconds, 20, "A stalled backfill does not wait out the budget.")
    }

    func testRechunkLeavesSourcesTheAppWouldNotResyncAndCountsThem() async throws {
        let fixture = try await outdatedDataDirectory()
        do {
            let database = try NotchBrainDatabase(url: fixture.databaseURL)
            let stored = try await database.connectorRecord(id: fixture.notesSourceID)
            var record = try XCTUnwrap(stored)
            record.status = .paused
            try await database.save(connectorRecord: record)
        }
        let (database, repository) = try await openStore(fixture)

        let outcome = try await preparer(database: database, repository: repository, databaseURL: fixture.databaseURL).rechunk()

        XCTAssertEqual(outcome.sources, 0)
        XCTAssertEqual(outcome.skippedByStatusSources, 1, "A paused source is not re-synced by the app after an upgrade.")
        XCTAssertEqual(try chunkStarts(of: fixture.longDocumentID, in: fixture.databaseURL), fixture.legacyStarts)
    }

    func testRechunkGoesThroughTheRepositorySoItsVerifiedHealthFollows() async throws {
        let fixture = try await outdatedDataDirectory()
        let (database, repository) = try await openStore(fixture)
        let before = await repository.verifiedIndexHealth(for: fixture.notesSourceID)

        let outcome = try await preparer(database: database, repository: repository, databaseURL: fixture.databaseURL).rechunk()

        let after = await repository.verifiedIndexHealth(for: fixture.notesSourceID)
        XCTAssertNotNil(before)
        XCTAssertEqual(after?.chunkCount, outcome.chunksAfter)
        let stored = try await database.verifiedIndexHealth(sourceID: fixture.notesSourceID)
        // Dates lose sub-second precision in SQLite; compare what the commit decides.
        XCTAssertEqual(after?.chunkCount, stored?.chunkCount, "The repository's cache matches the committed health.")
        XCTAssertEqual(after?.documentCount, stored?.documentCount)
        XCTAssertEqual(after?.contentRevision, stored?.contentRevision)
        XCTAssertNotEqual(after?.contentRevision, nil)
    }

    func testEmbedStopsOnAnIdentifierMismatchInsteadOfRunningOutTheBudget() async throws {
        let fixture = try await outdatedDataDirectory()
        let (database, repository) = try await openStore(fixture)
        let lines = LogLines()
        // nomic-embed-text is configured for 768 dimensions; a model that
        // answers with 2 makes the backfill store under `dim:native-2`.
        let preparer = EvalIndexPreparer(
            database: database,
            repository: repository,
            databaseURL: fixture.databaseURL,
            provider: ScriptedEvalProvider(answers: [:], embeddingModels: ["nomic-embed-text"]),
            embeddingModel: "nomic-embed-text",
            options: EvalPreparationOptions(steps: [.embed], budget: .seconds(60)),
            log: { lines.append($0) }
        )

        let outcome = try await preparer.embed()

        XCTAssertEqual(outcome.stopReason, .identifierMismatch)
        XCTAssertEqual(outcome.embeddedChunks, 0)
        XCTAssertLessThan(outcome.elapsedSeconds, 60)
        let current = EmbeddingIndex.currentIdentifier(embeddingModel: "nomic-embed-text")
        let learned = EmbeddingIndex.identifier(embeddingModel: "nomic-embed-text", outputDimension: 2)
        XCTAssertTrue(lines.all.contains { $0.contains("no vectors under the current identifier \(current)") && $0.contains(learned) })
    }

    // MARK: Cache guards

    func testPreparedCacheIsRefusedWhereItCouldTouchTheDataDirectory() throws {
        let root = try temporaryDirectory("guards")
        let snapshots = root.appendingPathComponent("snapshots", isDirectory: true)
        let snapshot = snapshots.appendingPathComponent("pre-upgrade", isDirectory: true)
        let live = root.appendingPathComponent("MacBrain", isDirectory: true)
        for directory in [snapshot, live] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        func refusal(_ data: URL, _ cacheRoot: URL) -> String? {
            RealDataEvalRunner.preparedCacheRefusal(dataDirectory: data, cacheRoot: cacheRoot, liveDataDirectory: live)
        }

        XCTAssertNil(refusal(snapshot, snapshots), "A snapshot next to its prepared copies is the normal layout.")
        XCTAssertNil(refusal(snapshot, root.appendingPathComponent("elsewhere")))
        XCTAssertNotNil(refusal(live, snapshots), "The live data directory is never cached.")
        XCTAssertNotNil(refusal(URL(fileURLWithPath: live.path + "/"), snapshots))
        XCTAssertNotNil(refusal(snapshot, snapshot), "The cache root is the data directory.")
        XCTAssertNotNil(refusal(snapshot, snapshot.appendingPathComponent("cache")), "The cache root is inside the data directory.")
        XCTAssertNotNil(refusal(snapshots, snapshots))
        XCTAssertNotNil(
            refusal(snapshots.appendingPathComponent("pre-upgrade-prepared-0123456789ab"), snapshots),
            "The data directory is a prepared copy that storing or pruning would replace."
        )
        XCTAssertNotNil(refusal(snapshots.appendingPathComponent("pre-upgrade-prepared-0123456789ab/inner"), snapshots))
    }

    func testLiveDataDirectoryRunsWithoutTheCache() async throws {
        let fixture = try await outdatedDataDirectory()
        let workspace = try temporaryDirectory("live")
        let lines = LogLines()
        var configuration = try preparedConfiguration(fixture: fixture, workspace: workspace)
        configuration.liveDataDirectory = fixture.directory
        configuration.log = { lines.append($0) }

        let result = try await RealDataEvalRunner(
            configuration: configuration,
            provider: ScriptedEvalProvider(answers: [:], embeddingModels: [Self.embeddingModel])
        ).run()

        XCTAssertNil(result.report.preparation.cacheKey)
        XCTAssertEqual(result.report.preparation.embed?.stopReason, .complete, "The steps still run on the copy.")
        XCTAssertTrue(lines.all.contains { $0.contains("prepared cache not used: the data directory is the app's live data directory") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.appendingPathComponent("snapshots").path))
    }

    func testStoringAPreparedCopyKeepsOnlyTheNewestTwoOfThatSnapshot() throws {
        let root = try temporaryDirectory("prune")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func entry(_ name: String, preparedAt: Date?) throws {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let preparedAt else { return }
            let key = EvalPreparedCacheKey.current(
                embeddingModel: Self.embeddingModel, steps: [.rechunk], sourceFingerprint: name,
                dataDirectory: root
            )
            try encoder.encode(EvalPreparedCache.Manifest(
                key: key, digest: key.digest, preparedAt: preparedAt, coverage: [], complete: true, stopReason: nil
            )).write(to: directory.appendingPathComponent(EvalPreparedCache.manifestFileName))
        }
        try entry("snap-prepared-aaaaaaaaaaa1", preparedAt: Date(timeIntervalSince1970: 1_000))
        try entry("snap-prepared-aaaaaaaaaaa2", preparedAt: Date(timeIntervalSince1970: 3_000))
        try entry("snap-prepared-aaaaaaaaaaa3", preparedAt: Date(timeIntervalSince1970: 2_000))
        try entry("snap", preparedAt: nil)
        try entry("other-prepared-aaaaaaaaaaa0", preparedAt: Date(timeIntervalSince1970: 1))
        try entry("snap-prepared-notahexdigest", preparedAt: nil)

        let removed = EvalPreparedCache.prune(root: root, snapshotName: "snap", keeping: 2)

        XCTAssertEqual(removed, 1)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
            ["snap-prepared-aaaaaaaaaaa2", "snap-prepared-aaaaaaaaaaa3", "snap", "other-prepared-aaaaaaaaaaa0", "snap-prepared-notahexdigest"],
            "Only the oldest prepared copy of this snapshot goes; the snapshot and other names stay."
        )
    }

    func testReusingAnIncompletePreparedCacheSaysSoAndContinues() async throws {
        let fixture = try await outdatedDataDirectory()
        let workspace = try temporaryDirectory("incomplete")
        let lines = LogLines()
        var configuration = try preparedConfiguration(fixture: fixture, workspace: workspace)
        configuration.preparation = EvalPreparationOptions(steps: [.embed], budget: .milliseconds(300), usesCache: true)
        configuration.log = { lines.append($0) }

        let first = try await RealDataEvalRunner(
            configuration: configuration,
            provider: ScriptedEvalProvider(answers: [:], embeddingDelay: .seconds(2), embeddingModels: [Self.embeddingModel])
        ).run()
        XCTAssertEqual(first.report.preparation.embed?.stopReason, .budget)
        XCTAssertTrue(lines.all.contains { $0.hasPrefix("prepare: coverage incomplete (") && $0.hasSuffix("stopReason budget") })
        XCTAssertTrue(try String(contentsOf: first.markdownURL, encoding: .utf8).contains("- Coverage incomplete ("))

        configuration.preparation = EvalPreparationOptions(steps: [.embed], usesCache: true)
        let second = try await RealDataEvalRunner(
            configuration: configuration,
            provider: ScriptedEvalProvider(answers: [:], embeddingModels: [Self.embeddingModel])
        ).run()

        let reused = try XCTUnwrap(second.report.preparation.reusedCache)
        XCTAssertFalse(reused.complete)
        XCTAssertEqual(reused.stopReason, "budget")
        XCTAssertTrue(lines.all.contains { $0.contains("coverage incomplete (\(reused.coveragePercent)%) — stopReason budget") && $0.hasPrefix("prepare: prepared cache") })
        XCTAssertTrue(
            try String(contentsOf: second.markdownURL, encoding: .utf8)
                .contains("- Reused prepared cache was incomplete: coverage incomplete (\(reused.coveragePercent)%) — stopReason budget")
        )
        XCTAssertEqual(second.report.preparation.embed?.stopReason, .complete, "The second run finishes what the first left.")
        XCTAssertGreaterThan(second.report.preparation.embed?.embeddedChunks ?? 0, 0)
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
            sourceFingerprint: EvalPreparedCacheKey.sourceFingerprint(of: fixture.directory),
            dataDirectory: fixture.directory
        )
        XCTAssertEqual(preparation.cacheKey, key.digest)
        XCTAssertEqual(preparation.indexIdentifier, key.indexIdentifier)
        XCTAssertEqual(preparation.rechunk?.documents, 1)
        XCTAssertEqual(preparation.embed?.stopReason, .complete)
        XCTAssertEqual(preparation.coverage.map(\.connector), ["appleMail", "appleNotes", "messages"])
        XCTAssertTrue(preparation.coverage.allSatisfy { $0.embeddedChunks == $0.liveChunks && $0.liveChunks > 0 })
        // Mail and Messages are rebuilt by their connectors on relaunch; the
        // counts show how many of their documents are still in the old shape.
        let coverageByKind = Dictionary(uniqueKeysWithValues: preparation.coverage.map { ($0.connector, $0) })
        XCTAssertEqual(coverageByKind["appleMail"]?.rebuiltByConnectorOnRelaunch, true)
        XCTAssertEqual(coverageByKind["appleMail"]?.legacyShapeDocuments, 1, "Only mail-row-77 has the old shape.")
        XCTAssertEqual(coverageByKind["messages"]?.rebuiltByConnectorOnRelaunch, true)
        XCTAssertEqual(coverageByKind["messages"]?.legacyShapeDocuments, 1, "The per-message document.")
        XCTAssertEqual(coverageByKind["appleNotes"]?.rebuiltByConnectorOnRelaunch, false)
        XCTAssertNil(coverageByKind["appleNotes"]?.legacyShapeDocuments)
        XCTAssertNil(preparation.reusedCache)
        XCTAssertTrue(lines.all.contains { $0.contains("appleMail, messages are rebuilt by their connector on relaunch") })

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
        XCTAssertTrue(markdown.contains("- Rebuilt by connector on relaunch: appleMail, messages."))
        XCTAssertTrue(markdown.contains("| Coverage | Rebuilt on relaunch | Legacy-shape documents |"))
        XCTAssertTrue(markdown.contains("| yes | 1 |"))
        XCTAssertTrue(markdown.contains("| no | – |"))
        XCTAssertFalse(markdown.contains("Coverage incomplete"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let recorded = try XCTUnwrap(object["preparation"] as? [String: Any])
        XCTAssertEqual(recorded["cacheKey"] as? String, key.digest)
        XCTAssertEqual(recorded["steps"] as? [String], ["rechunk", "embed"])
        let recordedCoverage = try XCTUnwrap(recorded["coverage"] as? [[String: Any]])
        XCTAssertEqual(
            recordedCoverage.map { $0["rebuiltByConnectorOnRelaunch"] as? Bool },
            [true, false, true]
        )
        XCTAssertTrue(recorded["reusedCache"] is NSNull)
        for content in [
            "Quartz decision", "Planning", "Nila Quill", "AUDITNOTES417", "NOTESQUARTZ417",
            "Old shape mail", "mail-row-77", "HARBOR316",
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
        // Every document is current for its kind (Messages has its own version).
        XCTAssertEqual(
            try strings(
                "SELECT COUNT(*) FROM documents d JOIN sources s ON s.id = d.source_id WHERE d.chunker_version != CASE s.kind WHEN 'messages' THEN \(DocumentChunker.messagesVersion) ELSE \(DocumentChunker.version) END",
                in: cachedDatabase
            ),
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
        XCTAssertEqual(second.report.preparation.reusedCache?.complete, true)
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

    /// A build that only changes how Messages is split starts from the
    /// prepared copy an earlier build left (here one written before the
    /// Messages version existed in the key), re-chunks Messages alone, and
    /// embeds nothing it already had.
    func testAPreparedCopyFromAnotherMessagesChunkerVersionIsTheStartingPoint() async throws {
        let fixture = try await outdatedDataDirectory()
        let workspace = try temporaryDirectory("seed")
        let lines = LogLines()
        var configuration = try preparedConfiguration(fixture: fixture, workspace: workspace)
        configuration.log = { lines.append($0) }
        let cacheRoot = try XCTUnwrap(configuration.preparedCacheRoot)
        let provider = ScriptedEvalProvider(
            answers: ["AUDITNOTES417": "The decision owner is Nila Quill. [S1]"],
            embeddingModels: [Self.embeddingModel]
        )
        let first = try await RealDataEvalRunner(configuration: configuration, provider: provider).run()
        let key = EvalPreparedCacheKey.current(
            embeddingModel: Self.embeddingModel,
            steps: [.rechunk, .embed],
            sourceFingerprint: EvalPreparedCacheKey.sourceFingerprint(of: fixture.directory),
            dataDirectory: fixture.directory
        )
        XCTAssertEqual(first.report.preparation.cacheKey, key.digest)
        XCTAssertEqual(first.report.preparation.messagesChunkerVersion, DocumentChunker.messagesVersion)
        XCTAssertNil(first.report.preparation.cacheSeededFrom)

        // Turn the stored copy into what the previous build stored: Messages
        // documents at the general version, and a manifest whose key has no
        // Messages version.
        let snapshotName = fixture.directory.lastPathComponent
        let current = cacheRoot.appendingPathComponent(key.directoryName(snapshotName: snapshotName))
        let oldKey = EvalPreparedCacheKey(
            schemaVersion: key.schemaVersion, chunkerVersion: key.chunkerVersion,
            indexIdentifier: key.indexIdentifier, steps: key.steps, sourceFingerprint: key.sourceFingerprint,
            dataDirectory: key.dataDirectory, messagesChunkerVersion: DocumentChunker.version
        )
        XCTAssertNotEqual(oldKey.digest, key.digest)
        XCTAssertTrue(key.canStart(from: oldKey))
        XCTAssertFalse(key.canStart(from: key))
        let old = cacheRoot.appendingPathComponent(oldKey.directoryName(snapshotName: snapshotName))
        try FileManager.default.moveItem(at: current, to: old)
        try execute(
            [
                "UPDATE documents SET chunker_version = \(DocumentChunker.version) WHERE source_id IN (SELECT id FROM sources WHERE kind = 'messages')",
                "PRAGMA wal_checkpoint(TRUNCATE)",
            ],
            in: old.appendingPathComponent("macbrain.sqlite")
        )
        let manifestURL = old.appendingPathComponent(EvalPreparedCache.manifestFileName)
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var storedKey = try XCTUnwrap(manifest["key"] as? [String: Any])
        storedKey["messagesChunkerVersion"] = nil
        manifest["key"] = storedKey
        manifest["digest"] = oldKey.digest
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        let notesChunks = try strings(
            "SELECT c.id FROM chunks c JOIN sources s ON s.id = c.source_id WHERE s.kind != 'messages' ORDER BY c.id",
            in: old.appendingPathComponent("macbrain.sqlite")
        )

        let embeddedBefore = provider.embeddedInputCount
        let second = try await RealDataEvalRunner(configuration: configuration, provider: provider).run()

        let preparation = second.report.preparation
        XCTAssertEqual(preparation.cacheKey, key.digest)
        XCTAssertFalse(preparation.cacheReused)
        XCTAssertEqual(preparation.cacheSeededFrom, oldKey.digest)
        XCTAssertEqual(preparation.rechunk?.sources, 1, "Only the Messages source is outdated.")
        XCTAssertEqual(preparation.embed?.embeddedChunks, 0, "Its document splits as before, so its vector stays.")
        XCTAssertEqual(preparation.embed?.stopReason, .complete)
        XCTAssertLessThanOrEqual(provider.embeddedInputCount - embeddedBefore, 1, "At most the question was embedded.")
        XCTAssertTrue(lines.all.contains { $0 == "prepare: starting from prepared cache \(oldKey.digest) made under another chunker version" })
        XCTAssertTrue(lines.all.contains { $0.hasPrefix("prepare rechunk: source 1/1 messages:") })
        XCTAssertTrue(
            try String(contentsOf: second.markdownURL, encoding: .utf8)
                .contains("- Started from prepared cache \(oldKey.digest) (made under another chunker version)")
        )
        let stored = cacheRoot.appendingPathComponent(key.directoryName(snapshotName: snapshotName))
        let storedDatabase = stored.appendingPathComponent("macbrain.sqlite")
        XCTAssertEqual(
            try strings("SELECT c.id FROM chunks c JOIN sources s ON s.id = c.source_id WHERE s.kind != 'messages' ORDER BY c.id", in: storedDatabase),
            notesChunks,
            "Chunks of other kinds are untouched."
        )
        XCTAssertEqual(
            try strings("SELECT COUNT(*) FROM documents d JOIN sources s ON s.id = d.source_id WHERE s.kind = 'messages' AND d.chunker_version != \(DocumentChunker.messagesVersion)", in: storedDatabase),
            ["0"]
        )
        XCTAssertEqual(EvalPreparedCache(key: key, root: cacheRoot, snapshotName: snapshotName).isUsable, true)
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
            for kind in [SourceConnectorKind.appleNotes, .appleMail, .messages] {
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
                if kind == .appleMail {
                    // A message of the old index without a Message-ID header.
                    documents.append(ConnectorDocument(
                        connectorID: record.id,
                        externalID: "mail-row-77",
                        title: "Old shape mail",
                        text: "An older mail document kept as the previous index stored it.",
                        sourceLabel: "Apple Mail",
                        createdAt: Date(timeIntervalSince1970: 2_200_000_000),
                        modifiedAt: Date(timeIntervalSince1970: 2_200_000_000),
                        metadata: [:]
                    ))
                }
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

    /// A prepared, cached run over the fixture with one lookup question.
    private func preparedConfiguration(
        fixture: OutdatedDataDirectory,
        workspace: URL
    ) throws -> RealDataEvalConfiguration {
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
        configuration.preparation = EvalPreparationOptions(steps: [.rechunk, .embed], usesCache: true)
        configuration.preparedCacheRoot = workspace.appendingPathComponent("snapshots", isDirectory: true)
        configuration.log = { _ in }
        return configuration
    }

    /// The fixture's database and a bootstrapped repository on it, as the
    /// runner opens its working copy.
    private func openStore(_ fixture: OutdatedDataDirectory) async throws -> (NotchBrainDatabase, LocalSourceRepository) {
        let database = try NotchBrainDatabase(url: fixture.databaseURL)
        let repository = LocalSourceRepository(
            fileURL: fixture.directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        return (database, repository)
    }

    private func preparer(
        database: NotchBrainDatabase,
        repository: LocalSourceRepository,
        databaseURL: URL,
        provider: any InferenceProvider = ScriptedEvalProvider(answers: [:], embeddingModels: [EvalPreparationTests.embeddingModel]),
        options: EvalPreparationOptions = EvalPreparationOptions(steps: [.rechunk, .embed]),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> EvalIndexPreparer {
        EvalIndexPreparer(
            database: database,
            repository: repository,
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
