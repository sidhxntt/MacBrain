import CryptoKit
import Foundation
import SQLite3
@testable import MacBrain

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

/// What `MACBRAIN_EVAL_PREPARE` and its companions ask for.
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

    /// Reads `MACBRAIN_EVAL_PREPARE` (`rechunk`, `embed`, or both separated
    /// by commas), `MACBRAIN_EVAL_PREPARE_BUDGET_MIN` (minutes, default 30)
    /// and `MACBRAIN_EVAL_PREPARED_CACHE` (`1` to cache). A value it does
    /// not understand is an error, so a typo never runs an unprepared eval
    /// that looks like a prepared one. The legacy `NOTCHBRAIN_*` names are
    /// read when the `MACBRAIN_*` ones are not set.
    static func parse(environment: [String: String]) throws -> EvalPreparationOptions {
        let environment = MacBrainEnvironment.resolved(environment)
        var steps = [EvalPreparationStep]()
        for raw in (environment["MACBRAIN_EVAL_PREPARE"] ?? "").split(separator: ",") {
            let name = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else { continue }
            guard let step = EvalPreparationStep(rawValue: name) else {
                throw EvalPreparationOptionsError(
                    description: "MACBRAIN_EVAL_PREPARE: unknown step \"\(name)\"; use rechunk, embed, or rechunk,embed."
                )
            }
            steps.append(step)
        }

        var budget = defaultBudget
        if let raw = environment["MACBRAIN_EVAL_PREPARE_BUDGET_MIN"]?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty {
            guard let minutes = Double(raw), minutes.isFinite, minutes > 0 else {
                throw EvalPreparationOptionsError(
                    description: "MACBRAIN_EVAL_PREPARE_BUDGET_MIN must be a positive number of minutes."
                )
            }
            budget = .milliseconds(Int64((minutes * 60_000).rounded()))
        }

        let usesCache: Bool
        switch environment["MACBRAIN_EVAL_PREPARED_CACHE"]?.trimmingCharacters(in: .whitespaces).lowercased() ?? "" {
        case "", "0", "false", "no": usesCache = false
        case "1", "true", "yes": usesCache = true
        case let other:
            throw EvalPreparationOptionsError(
                description: "MACBRAIN_EVAL_PREPARED_CACHE must be 1 or 0, not \"\(other)\"."
            )
        }
        return EvalPreparationOptions(steps: steps, budget: budget, usesCache: usesCache)
    }
}

/// Names a prepared copy. It holds everything that decides what preparing
/// produces, so a change to any of them never reuses a stale copy: the schema
/// version, the chunker versions (general and Messages), the embedding index
/// identifier (model, prefixes, dimensions, header, storage format), the
/// steps, the snapshot's standardized path, and its files (size and
/// modification time; never their contents).
struct EvalPreparedCacheKey: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let chunkerVersion: Int
    let indexIdentifier: String
    let steps: [EvalPreparationStep]
    let sourceFingerprint: String
    /// Standardized path of the data directory, so two snapshots with the
    /// same name in different places never share a prepared copy.
    let dataDirectory: String
    /// `DocumentChunker.messagesVersion`: how Messages documents are split.
    var messagesChunkerVersion = DocumentChunker.messagesVersion

    static func current(
        embeddingModel: String,
        steps: [EvalPreparationStep],
        sourceFingerprint: String,
        dataDirectory: URL
    ) -> EvalPreparedCacheKey {
        EvalPreparedCacheKey(
            schemaVersion: MacBrainDatabase.currentSchemaVersion,
            chunkerVersion: DocumentChunker.version,
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel),
            steps: steps,
            sourceFingerprint: sourceFingerprint,
            dataDirectory: EvalPaths.standardized(dataDirectory),
            messagesChunkerVersion: DocumentChunker.messagesVersion
        )
    }

    /// True when a copy prepared under `other` is a valid starting point for
    /// this key: everything matches but how documents are split. `rechunk`
    /// re-splits exactly the documents stored with another version for their
    /// kind, from their stored text, and keeps every chunk (and vector) that
    /// splits the same way, so starting there ends where starting from the
    /// snapshot would, while only the re-split kinds are embedded again.
    func canStart(from other: EvalPreparedCacheKey) -> Bool {
        other != self
            && other.schemaVersion == schemaVersion
            && other.indexIdentifier == indexIdentifier
            && other.steps == steps
            && other.sourceFingerprint == sourceFingerprint
            && other.dataDirectory == dataDirectory
            && steps.contains(.rechunk)
    }

    var material: String {
        [
            "schema=\(schemaVersion)",
            "chunker=\(chunkerVersion)",
            "messagesChunker=\(messagesChunkerVersion)",
            "embedding=\(indexIdentifier)",
            "steps=\(steps.map(\.rawValue).joined(separator: ","))",
            "source=\(sourceFingerprint)",
            "data=\(dataDirectory)",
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
        Self.directoryPrefix(snapshotName: snapshotName) + digest
    }

    /// `<snapshot name>-prepared-`: every prepared copy of one snapshot name.
    static func directoryPrefix(snapshotName: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let name = String(snapshotName.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return "\(name.isEmpty ? "data" : name)-prepared-"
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

extension EvalPreparedCacheKey {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, chunkerVersion, indexIdentifier, steps, sourceFingerprint, dataDirectory
        case messagesChunkerVersion
    }

    /// A manifest written before Messages had its own chunker version split
    /// Messages documents by the general rules: its `chunkerVersion`.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        chunkerVersion = try container.decode(Int.self, forKey: .chunkerVersion)
        indexIdentifier = try container.decode(String.self, forKey: .indexIdentifier)
        steps = try container.decode([EvalPreparationStep].self, forKey: .steps)
        sourceFingerprint = try container.decode(String.self, forKey: .sourceFingerprint)
        dataDirectory = try container.decode(String.self, forKey: .dataDirectory)
        messagesChunkerVersion = try container.decodeIfPresent(Int.self, forKey: .messagesChunkerVersion)
            ?? chunkerVersion
    }
}

enum EvalPaths {
    /// Absolute, `.`/`..` and symlinks resolved, no trailing slash.
    static func standardized(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// True when `path` is `ancestor` or lies inside it.
    static func isSameOrInside(_ path: String, _ ancestor: String) -> Bool {
        path == ancestor || path.hasPrefix(ancestor.hasSuffix("/") ? ancestor : ancestor + "/")
    }
}

/// Connector kinds whose connector, on the app's next sync, rebuilds a
/// source into document shapes an older snapshot does not have (new
/// documents and external IDs, not just new chunks). After an upgrade the
/// app re-syncs every source with outdated chunks, so these sources are
/// rebuilt by their connector, while `rechunk` re-splits the old documents
/// already stored. Their eval numbers therefore describe the re-chunked old
/// documents, not the index the app has after relaunch.
///
/// Only file-backed connectors whose fingerprints list every present
/// document take the unchanged-scan commit that `rechunk` reproduces. Add a
/// kind here whenever a connector that is not file-backed changes how it
/// builds documents; `legacyShapePredicate` counts the documents still in
/// the old shape (a SQL condition on `documents`, identifiers only).
enum EvalConnectorRebuild {
    struct Entry: Sendable {
        let change: String
        let legacyShapePredicate: String
    }

    static let kinds: [String: Entry] = [
        SourceConnectorKind.appleMail.rawValue: Entry(
            change: "full message bodies; connector state format 2 with a legacy backfill",
            // Documents of the old index whose message had no Message-ID header.
            legacyShapePredicate: "d.external_id LIKE 'mail-row-%'"
        ),
        SourceConnectorKind.messages.rawValue: Entry(
            change: "one document per conversation day instead of per message; connector state format 2",
            // Conversation-day documents are `messages:<chat>:<day>:<part>`;
            // the old index had one document per message, keyed by its GUID.
            legacyShapePredicate: "d.external_id NOT LIKE 'messages:%'"
        ),
    ]
}

/// Embedding coverage of one connector kind, counts only.
struct EvalConnectorCoverage: Codable, Equatable, Sendable {
    let connector: String
    let sources: Int
    let embeddedChunks: Int
    let liveChunks: Int
    /// Chunks the model could not embed on their own (set aside by the backfill).
    let setAsideChunks: Int
    /// The kind is in `EvalConnectorRebuild.kinds`: its connector rebuilds it
    /// into new document shapes on relaunch, so its numbers do not describe
    /// the post-relaunch index.
    var rebuiltByConnectorOnRelaunch = false
    /// Live documents still in the shape the connector replaces on relaunch;
    /// `nil` for kinds not in `EvalConnectorRebuild.kinds`.
    var legacyShapeDocuments: Int? = nil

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
                setAsideChunks: values.reduce(0) { $0 + min($1.skippedChunkCount, $1.missingChunkCount) },
                rebuiltByConnectorOnRelaunch: EvalConnectorRebuild.kinds[kind] != nil
            )
        }
    }

    static func total(_ rows: [EvalConnectorCoverage]) -> EvalConnectorCoverage {
        EvalConnectorCoverage(
            connector: "total",
            sources: rows.reduce(0) { $0 + $1.sources },
            embeddedChunks: rows.reduce(0) { $0 + $1.embeddedChunks },
            liveChunks: rows.reduce(0) { $0 + $1.liveChunks },
            setAsideChunks: rows.reduce(0) { $0 + $1.setAsideChunks },
            rebuiltByConnectorOnRelaunch: rows.contains(where: \.rebuiltByConnectorOnRelaunch),
            legacyShapeDocuments: rows.contains { $0.legacyShapeDocuments != nil }
                ? rows.reduce(0) { $0 + ($1.legacyShapeDocuments ?? 0) }
                : nil
        )
    }

    var coveragePercent: Int {
        liveChunks == 0 ? 100 : Int((Double(embeddedChunks) / Double(liveChunks) * 100).rounded(.down))
    }
}

struct EvalRechunkOutcome: Codable, Equatable, Sendable {
    /// Sources committed again with their documents re-chunked.
    var sources = 0
    /// Outdated documents those commits re-chunked.
    var documents = 0
    var chunksBefore = 0
    var chunksAfter = 0
    /// Sources with outdated documents left as they are because their status
    /// is neither ready nor failed (paused, needs authorization, …): the app
    /// does not re-sync those after an upgrade either.
    var skippedByStatusSources = 0
}

struct EvalEmbedOutcome: Codable, Equatable, Sendable {
    enum StopReason: String, Codable, Sendable {
        /// Every live chunk has a vector, or was set aside by the backfill.
        case complete
        /// The time budget ran out.
        case budget
        /// The backfill made no progress and has nothing scheduled within the budget.
        case stalled
        /// No vector exists under the current identifier while vectors exist
        /// under another one (for example, the model returned an unexpected
        /// output size), so coverage under the current identifier cannot grow.
        case identifierMismatch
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
    var schemaVersion = MacBrainDatabase.currentSchemaVersion
    var chunkerVersion = DocumentChunker.version
    var messagesChunkerVersion = DocumentChunker.messagesVersion
    /// The digest of the prepared copy, made under another chunker version,
    /// this run started from when its own key had none (`canStart(from:)`).
    var cacheSeededFrom: String?
    /// The identifier coverage is counted under.
    var indexIdentifier: String
    var rechunk: EvalRechunkOutcome?
    var embed: EvalEmbedOutcome?
    /// Per connector kind, sorted by name.
    var coverage: [EvalConnectorCoverage] = []
    /// What the reused prepared cache had reached when it was stored; `nil`
    /// when no cache was reused.
    var reusedCache: EvalCacheState?

    init(indexIdentifier: String) {
        self.indexIdentifier = indexIdentifier
    }

    enum CodingKeys: String, CodingKey {
        case steps, cacheKey, cacheReused, cacheSeededFrom, schemaVersion, chunkerVersion, messagesChunkerVersion
        case indexIdentifier, rechunk, embed, coverage, reusedCache
    }

    /// Writes every key; what did not run is an explicit `null`.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(steps, forKey: .steps)
        try container.encode(cacheKey, forKey: .cacheKey)
        try container.encode(cacheReused, forKey: .cacheReused)
        try container.encode(cacheSeededFrom, forKey: .cacheSeededFrom)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(chunkerVersion, forKey: .chunkerVersion)
        try container.encode(messagesChunkerVersion, forKey: .messagesChunkerVersion)
        try container.encode(indexIdentifier, forKey: .indexIdentifier)
        try container.encode(rechunk, forKey: .rechunk)
        try container.encode(embed, forKey: .embed)
        try container.encode(coverage, forKey: .coverage)
        try container.encode(reusedCache, forKey: .reusedCache)
    }
}

/// How far a stored prepared copy got, counts only.
struct EvalCacheState: Codable, Equatable, Sendable {
    let embeddedChunks: Int
    let liveChunks: Int
    let complete: Bool
    /// The `embed` stop reason of the run that stored it; `nil` without `embed`.
    let stopReason: String?

    var coveragePercent: Int {
        liveChunks == 0 ? 100 : Int((Double(embeddedChunks) / Double(liveChunks) * 100).rounded(.down))
    }

    /// `coverage incomplete (n%) — stopReason <reason>`.
    var incompleteLine: String {
        "coverage incomplete (\(coveragePercent)%) — stopReason \(stopReason ?? "none")"
    }
}

/// Runs the preparation steps on the eval's working copy. It is handed the
/// copy's database and never sees the snapshot it was made from.
struct EvalIndexPreparer {
    let database: MacBrainDatabase
    /// The working copy's repository: re-chunk commits go through it, as the
    /// app's do, so its verified-health cache and sources file follow.
    let repository: LocalSourceRepository
    /// The working copy's database file, for the read-only identifier query
    /// the database actor has no call for.
    let databaseURL: URL
    let provider: any InferenceProvider
    let embeddingModel: String
    let options: EvalPreparationOptions
    /// Receives counts-only progress lines.
    var log: @Sendable (String) -> Void = EvalProgressLog.write

    /// Re-chunks the sources the app re-syncs after an upgrade: those that
    /// hold documents split by an older chunker and whose status is ready or
    /// failed (`SourceLibraryStore.refreshSourcesWithOutdatedChunks`). Each
    /// goes through the repository commit the app makes after a file scan
    /// that found nothing new (`commitReconciledSourceGeneration` with no
    /// changed documents and every stored document present), which re-chunks
    /// from the stored text inside one verified transaction; no connector is
    /// read. Kinds in `EvalConnectorRebuild.kinds` are re-chunked the same
    /// way, but the app's connector would rebuild them instead.
    func rechunk() async throws -> EvalRechunkOutcome {
        var outcome = EvalRechunkOutcome()
        let outdated = await repository.sourceIDsWithOutdatedChunks()
        let records = await repository.allRecords()
            .filter { outdated.contains($0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        log("prepare rechunk: sources with outdated chunks \(records.count), chunker version \(DocumentChunker.version), messages \(DocumentChunker.messagesVersion)")
        for (index, record) in records.enumerated() {
            guard record.status == .ready || record.status == .failed else {
                outcome.skippedByStatusSources += 1
                log("prepare rechunk: source \(index + 1)/\(records.count) \(record.kind.rawValue) is \(record.status.rawValue), left as is")
                continue
            }
            let chunksBefore = try await database.indexHealth(sourceID: record.id)?.chunkCount ?? 0
            let outdatedDocuments = try await database.outdatedChunkDocumentCount(sourceID: record.id)
            let externalIDs = try EvalIndexQueries.liveExternalIDs(sourceID: record.id, in: databaseURL)
            let committed = try await repository.commitReconciledSourceGeneration(
                record: record,
                changedDocuments: [],
                presentExternalIDs: externalIDs
            )
            outcome.sources += 1
            outcome.documents += outdatedDocuments
            outcome.chunksBefore += chunksBefore
            outcome.chunksAfter += committed.chunkCount
            log(
                "prepare rechunk: source \(index + 1)/\(records.count) \(record.kind.rawValue): documents \(outdatedDocuments), chunks \(chunksBefore) -> \(committed.chunkCount)"
                    + (EvalConnectorRebuild.kinds[record.kind.rawValue] != nil ? " (rebuilt by its connector on relaunch)" : "")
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
            if current.embeddedChunks == 0 {
                let others = try EvalIndexQueries.vectorCountsByIdentifier(excluding: identifier, in: databaseURL)
                if !others.isEmpty {
                    let listed = others.keys.sorted().map { "\($0) (\(others[$0] ?? 0))" }.joined(separator: ", ")
                    log("prepare embed: no vectors under the current identifier \(identifier); vectors exist under \(listed)")
                    outcome.stopReason = .identifierMismatch
                    break
                }
            }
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

    /// Coverage under `identifier`, per connector kind. With `databaseURL`,
    /// kinds in `EvalConnectorRebuild.kinds` also get their legacy-shape
    /// document count.
    static func coverage(
        database: MacBrainDatabase,
        indexIdentifier identifier: String,
        databaseURL: URL? = nil
    ) async throws -> [EvalConnectorCoverage] {
        let kinds = Dictionary(
            uniqueKeysWithValues: try await database.allConnectorRecords().map { ($0.id, $0.kind.rawValue) }
        )
        var rows = EvalConnectorCoverage.rows(
            try await database.embeddingCoverage(indexIdentifier: identifier),
            kinds: kinds
        )
        if let databaseURL {
            for index in rows.indices {
                guard let entry = EvalConnectorRebuild.kinds[rows[index].connector] else { continue }
                rows[index].legacyShapeDocuments = try EvalIndexQueries.documentCount(
                    kind: rows[index].connector,
                    matching: entry.legacyShapePredicate,
                    in: databaseURL
                )
            }
        }
        return rows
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
/// Column reads for `EvalIndexQueries.rows`.
enum EvalSQLite {
    static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    static func double(_ statement: OpaquePointer, _ column: Int32) -> Double? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
    }

    static func blob(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        sqlite3_column_blob(statement, column).map {
            Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }
}

enum EvalIndexQueries {
    struct QueryError: Error, CustomStringConvertible {
        let description: String
    }

    /// Live vectors per index identifier other than `identifier`.
    static func vectorCountsByIdentifier(excluding identifier: String, in databaseURL: URL) throws -> [String: Int] {
        var counts = [String: Int]()
        try rows(
            "SELECT index_identifier, COUNT(*) FROM embeddings WHERE index_identifier != ? GROUP BY index_identifier",
            bindings: [identifier],
            in: databaseURL
        ) { statement in
            let name = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            counts[name] = Int(sqlite3_column_int64(statement, 1))
        }
        return counts
    }

    /// Live documents of one connector kind that satisfy `predicate` (a
    /// condition on `documents d`, from `EvalConnectorRebuild`).
    static func documentCount(kind: String, matching predicate: String, in databaseURL: URL) throws -> Int {
        var count = 0
        try rows(
            "SELECT COUNT(*) FROM documents d JOIN sources s ON s.id = d.source_id WHERE s.kind = ? AND d.is_deleted = 0 AND (\(predicate))",
            bindings: [kind],
            in: databaseURL
        ) { statement in
            count = Int(sqlite3_column_int64(statement, 0))
        }
        return count
    }

    /// Runs `sql` with text `bindings` on its own read-only connection and
    /// calls `body` for every row.
    static func rows(
        _ sql: String,
        bindings: [String],
        in databaseURL: URL,
        _ body: (OpaquePointer) -> Void
    ) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw QueryError(description: "The eval copy could not be opened for reading.")
        }
        sqlite3_busy_timeout(handle, 5_000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw QueryError(description: "The eval copy could not be queried.")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return }
            guard code == SQLITE_ROW else {
                throw QueryError(description: "The eval copy could not be read (code \(code)).")
            }
            body(statement)
        }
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
        /// The `embed` stop reason of the run that stored this copy.
        let stopReason: String?

        var state: EvalCacheState {
            let total = EvalConnectorCoverage.total(coverage)
            return EvalCacheState(
                embeddedChunks: total.embeddedChunks,
                liveChunks: total.liveChunks,
                complete: complete,
                stopReason: stopReason
            )
        }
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
        Self.manifest(in: directory)
    }

    private static func manifest(in directory: URL) -> Manifest? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(manifestFileName)) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Manifest.self, from: data)
    }

    /// The newest other prepared copy of the same snapshot that this key can
    /// start from (`EvalPreparedCacheKey.canStart(from:)`): a build that only
    /// changed how one kind is split then re-chunks and re-embeds that kind
    /// alone instead of preparing the whole snapshot again. Only
    /// `<name>-prepared-<12 hex>` directories holding a database are
    /// considered.
    func seed(snapshotName: String) -> (directory: URL, digest: String)? {
        let root = directory.deletingLastPathComponent()
        let prefix = EvalPreparedCacheKey.directoryPrefix(snapshotName: snapshotName)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let candidates: [(directory: URL, manifest: Manifest)] = names.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let digest = name.dropFirst(prefix.count)
            guard digest.count == 12, digest.allSatisfy(\.isHexDigit) else { return nil }
            let candidate = root.appendingPathComponent(name, isDirectory: true)
            guard candidate.standardizedFileURL != directory.standardizedFileURL,
                  FileManager.default.fileExists(
                    atPath: candidate.appendingPathComponent(RealDataEvalRunner.databaseFileName).path
                  ),
                  let manifest = Self.manifest(in: candidate),
                  manifest.digest == String(digest),
                  key.canStart(from: manifest.key) else { return nil }
            return (candidate, manifest)
        }
        return candidates
            .max { $0.manifest.preparedAt < $1.manifest.preparedAt }
            .map { ($0.directory, $0.manifest.digest) }
    }

    /// Replaces the cached copy with the working copy: a consistent snapshot
    /// of the open database, the sources file, and the manifest, written to a
    /// staging directory and moved into place.
    func store(
        workDirectory: URL,
        coverage: [EvalConnectorCoverage],
        complete: Bool,
        stopReason: String?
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
                complete: complete,
                stopReason: stopReason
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

    /// Removes older prepared copies of the same snapshot name, keeping the
    /// newest `keeping` (by when they were prepared). Returns how many were
    /// removed. Only `<name>-prepared-<12 hex>` directories are considered.
    @discardableResult
    static func prune(
        root: URL,
        snapshotName: String,
        keeping: Int = 2
    ) -> Int {
        let fileManager = FileManager.default
        let prefix = EvalPreparedCacheKey.directoryPrefix(snapshotName: snapshotName)
        let names = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        let entries: [(url: URL, preparedAt: Date)] = names.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let digest = name.dropFirst(prefix.count)
            guard digest.count == 12, digest.allSatisfy(\.isHexDigit) else { return nil }
            let url = root.appendingPathComponent(name, isDirectory: true)
            let manifest = try? Data(contentsOf: url.appendingPathComponent(manifestFileName))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let preparedAt = manifest.flatMap { try? decoder.decode(Manifest.self, from: $0) }?.preparedAt
                ?? ((try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date)
                ?? .distantPast
            return (url, preparedAt)
        }
        let stale = entries.sorted { $0.preparedAt > $1.preparedAt }.dropFirst(max(0, keeping))
        for entry in stale {
            try? fileManager.removeItem(at: entry.url)
        }
        return stale.count
    }
}
