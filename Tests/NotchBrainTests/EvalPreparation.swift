import CryptoKit
import Foundation
import SQLite3
@testable import NotchBrain

/// One opt-in step that brings the eval's copy of the index to the format the
/// current build produces, so the eval measures what the user gets after
/// relaunch instead of an index the build has only migrated.
enum EvalPreparationStep: String, Codable, CaseIterable, Sendable {
    /// Re-chunk documents split by an older `DocumentChunker`, from the text
    /// already stored in the database.
    case rechunk
    /// Run the app's embedding backfill until every live chunk has a vector
    /// for the current index identifier, or the time budget runs out.
    case embed
}

struct EvalPreparationOptionsError: Error, CustomStringConvertible {
    let description: String
}

/// What `NOTCHBRAIN_EVAL_PREPARE` and its companions ask for.
struct EvalPreparationOptions: Equatable, Sendable {
    static let defaultBudget: Duration = .seconds(30 * 60)

    /// In run order (`rechunk` before `embed`), without duplicates.
    var steps: [EvalPreparationStep] = []
    /// How long `embed` may run before the eval goes on with the coverage it has.
    var budget: Duration = Self.defaultBudget
    /// Keep the prepared copy under the snapshots directory and start from it
    /// next time. Only meaningful with at least one step.
    var usesCache = false
    /// How often `embed` prints its counts.
    var progressInterval: Duration = .seconds(30)

    static let none = EvalPreparationOptions()

    var isEmpty: Bool { steps.isEmpty }

    init(
        steps: [EvalPreparationStep] = [],
        budget: Duration = Self.defaultBudget,
        usesCache: Bool = false,
        progressInterval: Duration = .seconds(30)
    ) {
        self.steps = EvalPreparationStep.allCases.filter(steps.contains)
        self.budget = budget
        self.usesCache = usesCache
        self.progressInterval = progressInterval
    }

    /// Reads `NOTCHBRAIN_EVAL_PREPARE` (`rechunk`, `embed`, or both separated
    /// by commas), `NOTCHBRAIN_EVAL_PREPARE_BUDGET_MIN` (minutes, default 30)
    /// and `NOTCHBRAIN_EVAL_PREPARED_CACHE` (`1` to cache). A value it does
    /// not understand is an error, so a typo never runs an unprepared eval
    /// that looks like a prepared one.
    static func parse(environment: [String: String]) throws -> EvalPreparationOptions {
        var steps = [EvalPreparationStep]()
        for raw in (environment["NOTCHBRAIN_EVAL_PREPARE"] ?? "").split(separator: ",") {
            let name = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else { continue }
            guard let step = EvalPreparationStep(rawValue: name) else {
                throw EvalPreparationOptionsError(
                    description: "NOTCHBRAIN_EVAL_PREPARE: unknown step \"\(name)\"; use rechunk, embed, or rechunk,embed."
                )
            }
            steps.append(step)
        }

        var budget = defaultBudget
        if let raw = environment["NOTCHBRAIN_EVAL_PREPARE_BUDGET_MIN"]?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty {
            guard let minutes = Double(raw), minutes.isFinite, minutes > 0 else {
                throw EvalPreparationOptionsError(
                    description: "NOTCHBRAIN_EVAL_PREPARE_BUDGET_MIN must be a positive number of minutes."
                )
            }
            budget = .milliseconds(Int64((minutes * 60_000).rounded()))
        }

        let usesCache: Bool
        switch environment["NOTCHBRAIN_EVAL_PREPARED_CACHE"]?.trimmingCharacters(in: .whitespaces).lowercased() ?? "" {
        case "", "0", "false", "no": usesCache = false
        case "1", "true", "yes": usesCache = true
        case let other:
            throw EvalPreparationOptionsError(
                description: "NOTCHBRAIN_EVAL_PREPARED_CACHE must be 1 or 0, not \"\(other)\"."
            )
        }
        return EvalPreparationOptions(steps: steps, budget: budget, usesCache: usesCache)
    }
}

/// Names a prepared copy. It holds everything that decides what preparing
/// produces, so a change to any of them never reuses a stale copy: the schema
/// version, the chunker version, the embedding index identifier (model,
/// prefixes, dimensions, header, storage format), the steps, and the source
/// snapshot's files (size and modification time; never their contents).
struct EvalPreparedCacheKey: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let chunkerVersion: Int
    let indexIdentifier: String
    let steps: [EvalPreparationStep]
    let sourceFingerprint: String

    static func current(
        embeddingModel: String,
        steps: [EvalPreparationStep],
        sourceFingerprint: String
    ) -> EvalPreparedCacheKey {
        EvalPreparedCacheKey(
            schemaVersion: NotchBrainDatabase.currentSchemaVersion,
            chunkerVersion: DocumentChunker.version,
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel),
            steps: steps,
            sourceFingerprint: sourceFingerprint
        )
    }

    var material: String {
        [
            "schema=\(schemaVersion)",
            "chunker=\(chunkerVersion)",
            "embedding=\(indexIdentifier)",
            "steps=\(steps.map(\.rawValue).joined(separator: ","))",
            "source=\(sourceFingerprint)",
        ].joined(separator: "\n")
    }

    /// Short hash of `material`; the part of the directory name after
    /// `-prepared-`, and the key the results file records.
    var digest: String {
        SHA256.hash(data: Data(material.utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// `<snapshot name>-prepared-<digest>`.
    func directoryName(snapshotName: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let name = String(snapshotName.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return "\(name.isEmpty ? "data" : name)-prepared-\(digest)"
    }

    /// Sizes and modification times of the files a snapshot is made of. The
    /// `-shm` index is left out: any reader may rewrite it.
    static func sourceFingerprint(of dataDirectory: URL) -> String {
        let names = [
            RealDataEvalRunner.databaseFileName,
            RealDataEvalRunner.databaseFileName + "-wal",
            RealDataEvalRunner.sourcesFileName,
        ]
        return names.map { name in
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: dataDirectory.appendingPathComponent(name).path
            )
            guard let attributes else { return "\(name):absent" }
            let size = (attributes[.size] as? Int) ?? -1
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(name):\(size):\(String(format: "%.6f", modified))"
        }.joined(separator: ";")
    }
}

/// Embedding coverage of one connector kind, counts only.
struct EvalConnectorCoverage: Codable, Equatable, Sendable {
    let connector: String
    let sources: Int
    let embeddedChunks: Int
    let liveChunks: Int
    /// Chunks the model could not embed on their own (set aside by the backfill).
    let setAsideChunks: Int

    var pendingChunks: Int { max(0, liveChunks - embeddedChunks - setAsideChunks) }

    static func rows(
        _ coverage: [UUID: EmbeddingCoverage],
        kinds: [UUID: String]
    ) -> [EvalConnectorCoverage] {
        let grouped = Dictionary(grouping: coverage) { kinds[$0.key] ?? "unknown" }
        return grouped.keys.sorted().map { kind in
            let values = (grouped[kind] ?? []).map(\.value)
            return EvalConnectorCoverage(
                connector: kind,
                sources: values.count,
                embeddedChunks: values.reduce(0) { $0 + $1.embeddedChunkCount },
                liveChunks: values.reduce(0) { $0 + $1.liveChunkCount },
                setAsideChunks: values.reduce(0) { $0 + min($1.skippedChunkCount, $1.missingChunkCount) }
            )
        }
    }

    static func total(_ rows: [EvalConnectorCoverage]) -> EvalConnectorCoverage {
        EvalConnectorCoverage(
            connector: "total",
            sources: rows.reduce(0) { $0 + $1.sources },
            embeddedChunks: rows.reduce(0) { $0 + $1.embeddedChunks },
            liveChunks: rows.reduce(0) { $0 + $1.liveChunks },
            setAsideChunks: rows.reduce(0) { $0 + $1.setAsideChunks }
        )
    }
}

struct EvalRechunkOutcome: Codable, Equatable, Sendable {
    /// Sources committed again with their documents re-chunked.
    var sources = 0
    /// Outdated documents those commits re-chunked.
    var documents = 0
    var chunksBefore = 0
    var chunksAfter = 0
    /// Sources with outdated documents left as they are because their index
    /// is not verified (the app would not re-chunk them before a sync either).
    var unverifiedSources = 0
}

struct EvalEmbedOutcome: Codable, Equatable, Sendable {
    enum StopReason: String, Codable, Sendable {
        /// Every live chunk has a vector, or was set aside by the backfill.
        case complete
        /// The time budget ran out.
        case budget
        /// The backfill made no progress and has nothing scheduled within the budget.
        case stalled
    }

    var embeddedChunks = 0
    var elapsedSeconds = 0
    var budgetSeconds = 0
    var stopReason = StopReason.complete
}

/// Which preparation ran for a results file, and the coverage the questions
/// were asked against. Counts and identifiers only.
struct EvalPreparationReport: Codable, Equatable, Sendable {
    var steps: [EvalPreparationStep] = []
    /// `EvalPreparedCacheKey.digest` when the prepared cache was used.
    var cacheKey: String?
    var cacheReused = false
    var schemaVersion = NotchBrainDatabase.currentSchemaVersion
    var chunkerVersion = DocumentChunker.version
    /// The identifier coverage is counted under.
    var indexIdentifier: String
    var rechunk: EvalRechunkOutcome?
    var embed: EvalEmbedOutcome?
    /// Per connector kind, sorted by name.
    var coverage: [EvalConnectorCoverage] = []

    init(indexIdentifier: String) {
        self.indexIdentifier = indexIdentifier
    }

    enum CodingKeys: String, CodingKey {
        case steps, cacheKey, cacheReused, schemaVersion, chunkerVersion, indexIdentifier
        case rechunk, embed, coverage
    }

    /// Writes every key; what did not run is an explicit `null`.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(steps, forKey: .steps)
        try container.encode(cacheKey, forKey: .cacheKey)
        try container.encode(cacheReused, forKey: .cacheReused)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(chunkerVersion, forKey: .chunkerVersion)
        try container.encode(indexIdentifier, forKey: .indexIdentifier)
        try container.encode(rechunk, forKey: .rechunk)
        try container.encode(embed, forKey: .embed)
        try container.encode(coverage, forKey: .coverage)
    }
}

/// Runs the preparation steps on the eval's working copy. It is handed the
/// copy's database and never sees the snapshot it was made from.
struct EvalIndexPreparer {
    let database: NotchBrainDatabase
    /// The working copy's database file, for the read-only identifier query
    /// the database actor has no call for.
    let databaseURL: URL
    let provider: any InferenceProvider
    let embeddingModel: String
    let options: EvalPreparationOptions
    /// Receives counts-only progress lines.
    var log: @Sendable (String) -> Void = EvalProgressLog.write

    /// Re-chunks every verified source that holds documents split by an older
    /// chunker. Each source goes through the commit the app makes after a
    /// file scan that found nothing new (`commitReconciledSourceGeneration`
    /// with no changed documents and every stored document present), which
    /// re-chunks from the stored text inside one verified transaction; no
    /// connector is read.
    func rechunk() async throws -> EvalRechunkOutcome {
        var outcome = EvalRechunkOutcome()
        let sourceIDs = try await database.sourceIDsWithOutdatedChunks()
            .sorted { $0.uuidString < $1.uuidString }
        log("prepare rechunk: sources with outdated chunks \(sourceIDs.count), chunker version \(DocumentChunker.version)")
        for (index, sourceID) in sourceIDs.enumerated() {
            guard let record = try await database.connectorRecord(id: sourceID),
                  let health = try await database.verifiedIndexHealth(sourceID: sourceID) else {
                outcome.unverifiedSources += 1
                log("prepare rechunk: source \(index + 1)/\(sourceIDs.count) not verified, left as is")
                continue
            }
            let outdatedDocuments = try await database.outdatedChunkDocumentCount(sourceID: sourceID)
            let externalIDs = try EvalIndexQueries.liveExternalIDs(sourceID: sourceID, in: databaseURL)
            let committed = try await database.commitReconciledSourceGeneration(
                record: record,
                changedDocuments: [],
                presentExternalIDs: externalIDs,
                health: health
            )
            outcome.sources += 1
            outcome.documents += outdatedDocuments
            outcome.chunksBefore += health.chunkCount
            outcome.chunksAfter += committed.chunkCount
            log(
                "prepare rechunk: source \(index + 1)/\(sourceIDs.count) \(record.kind.rawValue): documents \(outdatedDocuments), chunks \(health.chunkCount) -> \(committed.chunkCount)"
            )
        }
        return outcome
    }

    /// Runs the app's embedding backfill (`IndexingJobCoordinator`, the same
    /// batching, retries and set-aside rules) until coverage is complete, the
    /// budget runs out, or the backfill stops making progress.
    func embed() async throws -> EvalEmbedOutcome {
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel)
        let coordinator = IndexingJobCoordinator(database: database)
        let clock = ContinuousClock()
        let startedAt = clock.now
        let deadline = startedAt + options.budget
        let atStart = try await totals(identifier: identifier)
        var outcome = EvalEmbedOutcome(budgetSeconds: Int(options.budget.components.seconds))
        log("prepare embed: \(progressLine(atStart)), budget \(outcome.budgetSeconds) s")

        while true {
            var current = try await totals(identifier: identifier)
            if current.pendingChunks == 0 {
                outcome.stopReason = .complete
                break
            }
            if clock.now >= deadline {
                outcome.stopReason = .budget
                break
            }
            let pendingBefore = current.pendingChunks
            let pass = Task {
                await coordinator.processPending(using: provider, embeddingModel: embeddingModel)
            }
            let interval = options.progressInterval
            let monitor = Task { () -> Bool in
                while true {
                    let remaining = clock.now.duration(to: deadline)
                    if remaining <= .zero {
                        pass.cancel()
                        await coordinator.cancelProcessing()
                        return true
                    }
                    do {
                        try await Task.sleep(for: min(interval, remaining))
                    } catch {
                        return false
                    }
                    if clock.now < deadline, let progress = try? await totals(identifier: identifier) {
                        log("prepare embed: \(progressLine(progress)), elapsed \(startedAt.duration(to: clock.now).components.seconds) s")
                    }
                }
            }
            let retryAt = await pass.value
            monitor.cancel()
            let budgetExpired = await monitor.value
            current = try await totals(identifier: identifier)
            if budgetExpired {
                outcome.stopReason = current.pendingChunks == 0 ? .complete : .budget
                break
            }
            if current.pendingChunks == 0 {
                outcome.stopReason = .complete
                break
            }
            // Progress is a chunk embedded or set aside by the backfill.
            guard current.pendingChunks == pendingBefore else { continue }
            // No progress: wait for the backfill's own retry time if it
            // falls inside the budget, otherwise stop.
            guard let retryAt else {
                outcome.stopReason = .stalled
                break
            }
            let wait = Duration.milliseconds(Int64(max(0, retryAt.timeIntervalSinceNow) * 1_000) + 1_000)
            guard clock.now + wait < deadline else {
                outcome.stopReason = .stalled
                break
            }
            log("prepare embed: no progress, retrying in \(wait.components.seconds) s")
            try await Task.sleep(for: wait)
        }

        let final = try await totals(identifier: identifier)
        outcome.embeddedChunks = max(0, final.embeddedChunks - atStart.embeddedChunks)
        outcome.elapsedSeconds = Int(startedAt.duration(to: clock.now).components.seconds)
        log("prepare embed: stopped (\(outcome.stopReason.rawValue)), \(progressLine(final)), embedded \(outcome.embeddedChunks) in \(outcome.elapsedSeconds) s")
        return outcome
    }

    /// Coverage under `identifier`, per connector kind.
    static func coverage(
        database: NotchBrainDatabase,
        indexIdentifier identifier: String
    ) async throws -> [EvalConnectorCoverage] {
        let kinds = Dictionary(
            uniqueKeysWithValues: try await database.allConnectorRecords().map { ($0.id, $0.kind.rawValue) }
        )
        return EvalConnectorCoverage.rows(
            try await database.embeddingCoverage(indexIdentifier: identifier),
            kinds: kinds
        )
    }

    private func totals(identifier: String) async throws -> EvalConnectorCoverage {
        EvalConnectorCoverage.total(try await Self.coverage(database: database, indexIdentifier: identifier))
    }

    private func progressLine(_ total: EvalConnectorCoverage) -> String {
        let percent = total.liveChunks == 0
            ? 100
            : Int((Double(total.embeddedChunks) / Double(total.liveChunks) * 100).rounded(.down))
        return "\(total.embeddedChunks) of \(total.liveChunks) chunks embedded (\(percent)%), set aside \(total.setAsideChunks)"
    }
}

/// Progress lines go straight to standard output, unbuffered, so a long
/// `embed` shows its counts while it runs even when the log is piped.
enum EvalProgressLog {
    @Sendable static func write(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}

/// Reads the working copy through its own read-only connection, for the one
/// question the database actor does not answer without loading document bodies.
enum EvalIndexQueries {
    struct QueryError: Error, CustomStringConvertible {
        let description: String
    }

    /// External IDs of a source's live documents.
    static func liveExternalIDs(sourceID: UUID, in databaseURL: URL) throws -> [String] {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw QueryError(description: "The eval copy could not be opened for reading.")
        }
        sqlite3_busy_timeout(handle, 5_000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(
            handle,
            "SELECT external_id FROM documents WHERE source_id = ? AND is_deleted = 0",
            -1,
            &statement,
            nil
        ) == SQLITE_OK else {
            throw QueryError(description: "The eval copy could not be queried.")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, sourceID.uuidString, -1, transient)
        var identifiers = [String]()
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else {
                throw QueryError(description: "The eval copy could not be read (code \(code)).")
            }
            identifiers.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
        }
        return identifiers
    }
}

/// A prepared copy kept under the snapshots directory:
/// `macbrain.sqlite`, `local-sources.json`, and `prepared.json` (the key and
/// the coverage it reached, counts only). It is personal data, like the
/// snapshot it was made from: readable by the user only, and gitignored.
struct EvalPreparedCache {
    static let manifestFileName = "prepared.json"

    struct Manifest: Codable, Equatable, Sendable {
        let key: EvalPreparedCacheKey
        let digest: String
        let preparedAt: Date
        let coverage: [EvalConnectorCoverage]
        let complete: Bool
    }

    let key: EvalPreparedCacheKey
    let directory: URL

    init(key: EvalPreparedCacheKey, root: URL, snapshotName: String) {
        self.key = key
        directory = root.appendingPathComponent(key.directoryName(snapshotName: snapshotName), isDirectory: true)
    }

    /// True when the directory holds a prepared copy made under this exact key.
    var isUsable: Bool {
        guard FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(RealDataEvalRunner.databaseFileName).path
        ), let manifest else { return false }
        return manifest.key == key
    }

    var manifest: Manifest? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.manifestFileName)) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Manifest.self, from: data)
    }

    /// Replaces the cached copy with the working copy: a consistent snapshot
    /// of the open database, the sources file, and the manifest, written to a
    /// staging directory and moved into place.
    func store(
        workDirectory: URL,
        coverage: [EvalConnectorCoverage],
        complete: Bool
    ) throws {
        let fileManager = FileManager.default
        let root = directory.deletingLastPathComponent()
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(
            ".\(directory.lastPathComponent).staging-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: staging,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            try EvalDatabaseSnapshot.onlineBackup(
                from: workDirectory.appendingPathComponent(RealDataEvalRunner.databaseFileName),
                to: staging.appendingPathComponent(RealDataEvalRunner.databaseFileName)
            )
            let sources = workDirectory.appendingPathComponent(RealDataEvalRunner.sourcesFileName)
            if fileManager.fileExists(atPath: sources.path) {
                try fileManager.copyItem(
                    at: sources,
                    to: staging.appendingPathComponent(RealDataEvalRunner.sourcesFileName)
                )
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(Manifest(
                key: key,
                digest: key.digest,
                preparedAt: .now,
                coverage: coverage,
                complete: complete
            )).write(to: staging.appendingPathComponent(Self.manifestFileName))

            var retired: URL?
            if fileManager.fileExists(atPath: directory.path) {
                let old = root.appendingPathComponent(
                    ".\(directory.lastPathComponent).old-\(UUID().uuidString)",
                    isDirectory: true
                )
                try fileManager.moveItem(at: directory, to: old)
                retired = old
            }
            try fileManager.moveItem(at: staging, to: directory)
            if let retired { try? fileManager.removeItem(at: retired) }
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }
}
