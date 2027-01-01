import Foundation
import OSLog
import SQLite3

enum DatabaseWriteFailurePoint: Sendable { case afterDocument }
enum SourceGenerationFailurePoint: Sendable { case afterDocuments }

enum MacBrainDatabaseError: LocalizedError, Equatable, Sendable {
    case openFailed(String)
    case sqlite(String)
    case unsupportedSchema(Int)
    case injectedFailure

    var errorDescription: String? {
        switch self {
        case .openFailed(let message), .sqlite(let message): message
        case .unsupportedSchema(let version): "This MacBrain database uses unsupported schema version \(version)."
        case .injectedFailure: "Database write intentionally interrupted."
        }
    }
}

struct DatabaseSourceRevisionState: Sendable {
    let records: [ConnectorRecord]
    let health: [ConnectorIndexHealth]
}

actor MacBrainDatabase: VectorStore, EmbeddingVectorSource {
    static let currentSchemaVersion = 30

    private let logger = Logger(subsystem: "com.macbrain.app", category: "connector-index")
    private let url: URL
    private let connection: SQLiteConnection
    private let vectorIndex = EmbeddingVectorIndex(configuration: .init(defaults: .standard))
    private(set) var schemaVersion = 0
    /// How many times `embeddingCoverage` has run. That count is proportional
    /// to the whole index, so tests hold its callers to "once per pass".
    private(set) var embeddingCoverageQueryCount = 0
    /// Each source's fingerprints as `source_file_fingerprints` holds them.
    /// A record handed back for saving normally still shares this storage,
    /// which makes "did they change?" a constant-time comparison instead of a
    /// pass over tens of thousands of entries.
    private var storedFileFingerprints: [UUID: [String: FileFingerprint]] = [:]

    init() throws {
        try self.init(url: MacBrainDatabase.defaultURL())
    }

    /// `installsLexicalRankFunction: false` leaves keyword ranking on SQLite's
    /// built-in `bm25()`, the path taken when the function cannot be
    /// installed. Tests use it to exercise that path.
    init(url: URL, installsLexicalRankFunction: Bool = true) throws {
        self.url = url
        connection = try SQLiteConnection(url: url, installsLexicalRankFunction: installsLexicalRankFunction)
    }

    func migrate() throws {
        try migrate(upTo: Self.currentSchemaVersion)
    }

    /// Applies the pending migrations up to and including `maximumVersion`.
    /// Tests pass an older version to get a database as an earlier build left
    /// it; any other call on the database then migrates the rest.
    func migrate(upTo maximumVersion: Int) throws {
        let current = try connection.integer("PRAGMA user_version")
        guard current <= Self.currentSchemaVersion else {
            throw MacBrainDatabaseError.unsupportedSchema(current)
        }

        for migration in migrations where migration.version > current && migration.version <= maximumVersion {
            try connection.transaction {
                for statement in migration.statements {
                    try connection.execute(statement)
                }
                try migration.afterStatements?(connection)
                try connection.execute("PRAGMA user_version = \(migration.version)")
                try connection.execute(
                    "INSERT INTO schema_migrations(version, applied_at) VALUES (?, ?)",
                    [.integer(migration.version), .double(Date.now.timeIntervalSince1970)]
                )
            }
        }
        schemaVersion = try connection.integer("PRAGMA user_version")
    }

    func save(source: StoredSource) throws {
        try ensureMigrated()
        try connection.execute(
            """
            INSERT INTO sources(id, kind, display_name, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET kind = excluded.kind, display_name = excluded.display_name, updated_at = excluded.updated_at
            """,
            [.text(source.id.uuidString), .text(source.kind), .text(source.displayName), .double(source.createdAt.timeIntervalSince1970), .double(source.updatedAt.timeIntervalSince1970)]
        )
    }

    func save(connectorRecord: ConnectorRecord) throws {
        try ensureMigrated()
        try atomically {
            try save(
                source: StoredSource(
                    id: connectorRecord.id,
                    kind: connectorRecord.kind.rawValue,
                    displayName: connectorRecord.displayName,
                    updatedAt: connectorRecord.lastSuccessfulSync ?? .now
                )
            )
            try connection.execute(
                "INSERT INTO source_records(source_id, record_json) VALUES (?, ?) ON CONFLICT(source_id) DO UPDATE SET record_json = excluded.record_json",
                [.text(connectorRecord.id.uuidString), .blob(try Self.recordJSON(connectorRecord))]
            )
            try saveFileFingerprints(
                connectorRecord.configuration.fileFingerprints,
                sourceID: connectorRecord.id
            )
        }
    }

    func connectorRecord(id: UUID) throws -> ConnectorRecord? {
        try ensureMigrated()
        guard let row = try connection.row("SELECT record_json FROM source_records WHERE source_id = ?", [.text(id.uuidString)]) else { return nil }
        return try connectorRecord(fromJSON: row.data("record_json"))
    }

    func allConnectorRecords() throws -> [ConnectorRecord] {
        try ensureMigrated()
        return try connection.rows(
            "SELECT record_json FROM source_records ORDER BY source_id"
        ).map { row in
            try connectorRecord(fromJSON: row.data("record_json"))
        }
    }

    /// A record as `source_records` stores it: without its fingerprints.
    /// A large folder has tens of thousands of them. Kept in this row they were
    /// re-encoded on every status change and decoded by every reader of it.
    private static func recordJSON(_ record: ConnectorRecord) throws -> Data {
        var stored = record
        stored.configuration.fileFingerprints = [:]
        return try JSONEncoder().encode(stored)
    }

    private func connectorRecord(fromJSON data: Data) throws -> ConnectorRecord {
        var record = try JSONDecoder().decode(ConnectorRecord.self, from: data)
        let stored = try fileFingerprints(sourceID: record.id)
        // A row that still carries fingerprints was written before they moved
        // and has none in the table yet; its next save moves them.
        if !stored.isEmpty || record.configuration.fileFingerprints.isEmpty {
            record.configuration.fileFingerprints = stored
        }
        return record
    }

    /// Removes every fingerprint of a source, so its next scan reads each
    /// item again instead of trusting what an earlier scan recorded.
    func clearFileFingerprints(sourceID: UUID) throws {
        try ensureMigrated()
        try atomically {
            try saveFileFingerprints([:], sourceID: sourceID)
        }
    }

    private func fileFingerprints(sourceID: UUID) throws -> [String: FileFingerprint] {
        if let stored = storedFileFingerprints[sourceID] { return stored }
        let rows = try connection.rows(
            "SELECT fingerprint_key, byte_count, modified_at, document_external_ids, scan_note FROM source_file_fingerprints WHERE source_id = ?",
            [.text(sourceID.uuidString)]
        )
        var fingerprints: [String: FileFingerprint] = [:]
        fingerprints.reserveCapacity(rows.count)
        let decoder = JSONDecoder()
        for row in rows {
            let key = try row.text("fingerprint_key")
            let documentExternalIDs: [String]
            if let encoded = try? row.data("document_external_ids") {
                documentExternalIDs = try decoder.decode([String].self, from: encoded)
            } else {
                documentExternalIDs = [key]
            }
            fingerprints[key] = FileFingerprint(
                byteCount: Int64(try row.integer("byte_count")),
                // Seconds since the reference date, exactly as `Date` holds
                // them. A fingerprint matches only on an identical date, so a
                // conversion that rounds would make every file look modified.
                modifiedAt: (try? row.double("modified_at")).map(Date.init(timeIntervalSinceReferenceDate:)),
                documentExternalIDs: documentExternalIDs,
                scanNote: try? row.text("scan_note")
            )
        }
        storedFileFingerprints[sourceID] = fingerprints
        return fingerprints
    }

    /// Writes only the entries that differ from what the table holds.
    private func saveFileFingerprints(_ fingerprints: [String: FileFingerprint], sourceID: UUID) throws {
        let stored = try fileFingerprints(sourceID: sourceID)
        guard stored != fingerprints else { return }
        if fingerprints.isEmpty {
            try connection.execute(
                "DELETE FROM source_file_fingerprints WHERE source_id = ?",
                [.text(sourceID.uuidString)]
            )
        } else {
            try connection.withPreparedStatement(Self.upsertNotedFileFingerprintSQL) { upsert in
                for (key, fingerprint) in fingerprints where stored[key] != fingerprint {
                    try upsert(
                        try Self.fileFingerprintBindings(sourceID: sourceID.uuidString, key: key, fingerprint: fingerprint)
                            + [fingerprint.scanNote.map(SQLiteValue.text) ?? .null]
                    )
                }
            }
            try connection.withPreparedStatement(
                "DELETE FROM source_file_fingerprints WHERE source_id = ? AND fingerprint_key = ?"
            ) { delete in
                for key in stored.keys where fingerprints[key] == nil {
                    try delete([.text(sourceID.uuidString), .text(key)])
                }
            }
        }
        storedFileFingerprints[sourceID] = fingerprints
    }

    /// The runtime form, with the scan note of migration 30.
    fileprivate static let upsertNotedFileFingerprintSQL = """
        INSERT INTO source_file_fingerprints(source_id, fingerprint_key, byte_count, modified_at, document_external_ids, scan_note)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(source_id, fingerprint_key) DO UPDATE SET
            byte_count = excluded.byte_count,
            modified_at = excluded.modified_at,
            document_external_ids = excluded.document_external_ids,
            scan_note = excluded.scan_note
        """

    /// The form migration 24 writes with, before `scan_note` exists. It must
    /// keep naming only the columns of that schema.
    fileprivate static let upsertFileFingerprintSQL = """
        INSERT INTO source_file_fingerprints(source_id, fingerprint_key, byte_count, modified_at, document_external_ids)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(source_id, fingerprint_key) DO UPDATE SET
            byte_count = excluded.byte_count,
            modified_at = excluded.modified_at,
            document_external_ids = excluded.document_external_ids
        """

    fileprivate static func fileFingerprintBindings(
        sourceID: String,
        key: String,
        fingerprint: FileFingerprint
    ) throws -> [SQLiteValue] {
        [
            .text(sourceID),
            .text(key),
            .integer(Int(fingerprint.byteCount)),
            fingerprint.modifiedAt.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
            // Almost every file is one document named by its own key; NULL
            // says so without a JSON array per row.
            fingerprint.documentExternalIDs == [key]
                ? .null
                : .blob(try JSONEncoder().encode(fingerprint.documentExternalIDs)),
        ]
    }

    /// Runs `body` as one transaction, joining the caller's if one is open.
    /// If it fails, the fingerprint cache goes back to what the table still holds.
    private func atomically(_ body: () throws -> Void) throws {
        let fingerprintsBefore = storedFileFingerprints
        do {
            if connection.isInTransaction {
                try body()
            } else {
                try connection.transaction(body)
            }
        } catch {
            storedFileFingerprints = fingerprintsBefore
            throw error
        }
    }

    func save(indexHealth: ConnectorIndexHealth) throws {
        try ensureMigrated()
        try connection.execute(
            """
            INSERT INTO source_index_state(
                source_id, document_count, chunk_count, content_revision,
                initial_sync_completed, last_successful_sync, last_verified_at, last_error
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(source_id) DO UPDATE SET
                document_count = excluded.document_count,
                chunk_count = excluded.chunk_count,
                content_revision = excluded.content_revision,
                initial_sync_completed = excluded.initial_sync_completed,
                last_successful_sync = excluded.last_successful_sync,
                last_verified_at = excluded.last_verified_at,
                last_error = excluded.last_error
            """,
            indexHealth.bindings
        )
    }

    func indexHealth(sourceID: UUID) throws -> ConnectorIndexHealth? {
        try ensureMigrated()
        guard let row = try connection.row(
            """
            SELECT source_id, document_count, chunk_count, content_revision,
                   initial_sync_completed, last_successful_sync, last_verified_at, last_error
            FROM source_index_state WHERE source_id = ?
            """,
            [.text(sourceID.uuidString)]
        ) else { return nil }
        return try ConnectorIndexHealth(row: row)
    }

    func allIndexHealth() throws -> [UUID: ConnectorIndexHealth] {
        try ensureMigrated()
        let rows = try connection.rows(
            """
            SELECT source_id, document_count, chunk_count, content_revision,
                   initial_sync_completed, last_successful_sync, last_verified_at, last_error
            FROM source_index_state
            """
        )
        return Dictionary(uniqueKeysWithValues: try rows.map { row in
            let health = try ConnectorIndexHealth(row: row)
            return (health.sourceID, health)
        })
    }

    func sourceRevisionState() throws -> DatabaseSourceRevisionState {
        try ensureMigrated()
        return DatabaseSourceRevisionState(
            records: try allConnectorRecords(),
            health: Array(try allIndexHealth().values)
        )
    }

    func verifiedIndexHealth(sourceID: UUID) throws -> ConnectorIndexHealth? {
        try ensureMigrated()
        guard let health = try indexHealth(sourceID: sourceID), health.isSearchable else {
            return nil
        }
        let counts = try sourceIndexCounts(sourceID: sourceID)
        guard counts.documentCount == health.documentCount,
              counts.chunkCount == health.chunkCount,
              counts.ftsCount == counts.chunkCount else {
            return nil
        }
        return health
    }

    func sourceIndexIsIntact(sourceID: UUID, expectedDocumentCount: Int) throws -> Bool {
        try ensureMigrated()
        let counts = try sourceIndexCounts(sourceID: sourceID)
        return counts.documentCount == expectedDocumentCount
            && counts.ftsCount == counts.chunkCount
    }

    func setMetadata(_ key: String, value: String) throws {
        try ensureMigrated()
        try connection.execute(
            "INSERT INTO app_metadata(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [.text(key), .text(value)]
        )
    }

    func metadata(_ key: String) throws -> String? {
        try ensureMigrated()
        return try connection.row(
            "SELECT value FROM app_metadata WHERE key = ?",
            [.text(key)]
        )?.text("value")
    }

    func commitSourceGeneration(
        record: ConnectorRecord,
        documents: [StoredDocument],
        health: ConnectorIndexHealth,
        failurePoint: SourceGenerationFailurePoint? = nil
    ) throws -> ConnectorIndexHealth {
        try ensureMigrated()
        guard record.id == health.sourceID,
              documents.allSatisfy({ $0.sourceID == record.id }) else {
            throw MacBrainDatabaseError.sqlite("A source generation contained mismatched source identifiers.")
        }

        var committedHealth = health
        try atomically {
            // The parent row must exist before documents can satisfy their
            // foreign key. The transaction still rolls this write back with
            // the generation if any subsequent verification fails.
            try save(
                source: StoredSource(
                    id: record.id,
                    kind: record.kind.rawValue,
                    displayName: record.displayName,
                    updatedAt: record.lastSuccessfulSync ?? .now
                )
            )
            try replaceSourceDocumentsInTransaction(sourceID: record.id, documents: documents)
            try rechunkOutdatedDocuments(sourceID: record.id)
            if failurePoint == .afterDocuments {
                throw MacBrainDatabaseError.injectedFailure
            }

            let sourceBinding: [SQLiteValue] = [.text(record.id.uuidString)]
            let documentCount = try connection.integer(
                "SELECT COUNT(*) FROM documents WHERE source_id = ? AND is_deleted = 0",
                sourceBinding
            )
            let chunkCount = try connection.integer(
                """
                SELECT COUNT(*)
                FROM chunks c
                JOIN documents d ON d.id = c.document_id
                WHERE c.source_id = ? AND c.is_deleted = 0 AND d.is_deleted = 0
                """,
                sourceBinding
            )
            let ftsCount = try connection.integer(
                """
                SELECT COUNT(*)
                FROM chunks c
                JOIN documents d ON d.id = c.document_id
                JOIN chunks_fts_content f ON f.c0 = c.id
                WHERE c.source_id = ? AND c.is_deleted = 0 AND d.is_deleted = 0
                """,
                sourceBinding
            )
            guard ftsCount == chunkCount else {
                throw MacBrainDatabaseError.sqlite(
                    "The source index verification found \(chunkCount) chunks but \(ftsCount) search rows."
                )
            }

            committedHealth.documentCount = documentCount
            committedHealth.chunkCount = chunkCount

            var committedRecord = record
            committedRecord.documentCount = documentCount
            try save(connectorRecord: committedRecord)
            try save(indexHealth: committedHealth)
        }
        return committedHealth
    }

    /// Commits a file-backed generation from its changed documents and the
    /// complete set of external IDs observed by the scan. Unchanged document
    /// bodies stay in SQLite and are never decoded into application memory.
    func commitReconciledSourceGeneration(
        record: ConnectorRecord,
        changedDocuments: [StoredDocument],
        presentExternalIDs: [String],
        health: ConnectorIndexHealth
    ) throws -> ConnectorIndexHealth {
        try ensureMigrated()
        guard record.id == health.sourceID,
              changedDocuments.allSatisfy({ $0.sourceID == record.id }) else {
            throw MacBrainDatabaseError.sqlite("A reconciled source generation contained mismatched source identifiers.")
        }

        let presentIDs = Set(presentExternalIDs)
        var changedByExternalID: [String: StoredDocument] = [:]
        for document in changedDocuments {
            changedByExternalID[document.externalID] = document
        }
        guard Set(changedByExternalID.keys).isSubset(of: presentIDs) else {
            throw MacBrainDatabaseError.sqlite("A reconciled source generation changed a document that was not present in the completed scan.")
        }

        var committedHealth = health
        let reconciliationStartedAt = Date.now
        try atomically {
            try save(
                source: StoredSource(
                    id: record.id,
                    kind: record.kind.rawValue,
                    displayName: record.displayName,
                    updatedAt: record.lastSuccessfulSync ?? .now
                )
            )

            let existingRows = try connection.rows(
                "SELECT id, external_id, content_hash, created_at, modified_at, metadata FROM documents WHERE source_id = ? AND is_deleted = 0",
                [.text(record.id.uuidString)]
            )
            let existingByExternalID = Dictionary(
                uniqueKeysWithValues: try existingRows.map { row in
                    (try row.text("external_id"), ExistingSourceDocument(
                        id: try row.text("id"),
                        contentHash: try row.text("content_hash"),
                        createdAt: row.optionalDate("created_at"),
                        modifiedAt: row.optionalDate("modified_at"),
                        metadata: row.stringDictionary("metadata")
                    ))
                }
            )

            let removed = existingByExternalID
                .filter { presentIDs.contains($0.key) == false }
                .map(\.value)
            let changed = changedByExternalID.values.filter { document in
                guard let existing = existingByExternalID[document.externalID] else {
                    return true
                }
                return Self.requiresDocumentReplacement(existing: existing, incoming: document)
            }
            logger.notice(
                "Reconcile plan: \(record.kind.rawValue, privacy: .public), changed \(changed.count, privacy: .public), removed \(removed.count, privacy: .public), present \(presentIDs.count, privacy: .public), elapsed_ms \(Int(Date.now.timeIntervalSince(reconciliationStartedAt) * 1_000), privacy: .public)"
            )

            try deleteSourceDocuments(
                removed + changed.compactMap { existingByExternalID[$0.externalID] }
            )
            let deletionFinishedAt = Date.now
            logger.notice(
                "Reconcile deletion complete: \(record.kind.rawValue, privacy: .public), elapsed_ms \(Int(deletionFinishedAt.timeIntervalSince(reconciliationStartedAt) * 1_000), privacy: .public)"
            )
            try insertSourceDocuments(changed)
            try rechunkOutdatedDocuments(sourceID: record.id)
            let insertionFinishedAt = Date.now
            logger.notice(
                "Reconcile insertion complete: \(record.kind.rawValue, privacy: .public), elapsed_ms \(Int(insertionFinishedAt.timeIntervalSince(deletionFinishedAt) * 1_000), privacy: .public)"
            )

            let counts = try sourceIndexCounts(sourceID: record.id)
            guard counts.ftsCount == counts.chunkCount else {
                throw MacBrainDatabaseError.sqlite(
                    "The source index verification found \(counts.chunkCount) chunks but \(counts.ftsCount) search rows."
                )
            }

            committedHealth.documentCount = counts.documentCount
            committedHealth.chunkCount = counts.chunkCount
            committedHealth.contentRevision = try sourceContentRevision(sourceID: record.id)

            var committedRecord = record
            committedRecord.documentCount = counts.documentCount
            try save(connectorRecord: committedRecord)
            try save(indexHealth: committedHealth)
        }
        logger.notice(
            "Reconcile verified: \(record.kind.rawValue, privacy: .public), documents \(committedHealth.documentCount, privacy: .public), chunks \(committedHealth.chunkCount, privacy: .public), elapsed_ms \(Int(Date.now.timeIntervalSince(reconciliationStartedAt) * 1_000), privacy: .public)"
        )
        return committedHealth
    }

    /// Records a sync that found a source identical to its verified
    /// generation: the record and the health row's sync time, together.
    func confirmUnchangedSourceGeneration(
        record: ConnectorRecord,
        health: ConnectorIndexHealth
    ) throws {
        try ensureMigrated()
        guard record.id == health.sourceID else {
            throw MacBrainDatabaseError.sqlite("A confirmed source generation contained mismatched source identifiers.")
        }
        try atomically {
            try save(connectorRecord: record)
            try save(indexHealth: health)
        }
    }

    /// How many documents of a source were split by another `DocumentChunker`
    /// version than the one for its kind. Answered from
    /// `documents_chunker_version_index` alone.
    func outdatedChunkDocumentCount(sourceID: UUID) throws -> Int {
        try ensureMigrated()
        return try connection.integer(
            "SELECT COUNT(*) FROM documents WHERE source_id = ?1 AND (chunker_version < ?2 OR chunker_version > ?2)",
            [.text(sourceID.uuidString), .integer(try chunker(forSourceID: sourceID).version)]
        )
    }

    /// How documents of a source are split: by the rules for its kind.
    /// A source without a row (none can hold documents) gets the general rules.
    private func chunker(forSourceID sourceID: UUID) throws -> DocumentChunker {
        let kind = try connection.row(
            "SELECT kind FROM sources WHERE id = ?",
            [.text(sourceID.uuidString)]
        ).map { try $0.text("kind") } ?? ""
        return DocumentChunker.forSource(kind: kind)
    }

    func source(id: UUID) throws -> StoredSource? {
        try ensureMigrated()
        guard let row = try connection.row("SELECT id, kind, display_name, created_at, updated_at FROM sources WHERE id = ?", [.text(id.uuidString)]) else { return nil }
        return StoredSource(
            id: try row.uuid("id"),
            kind: try row.text("kind"),
            displayName: try row.text("display_name"),
            createdAt: try row.date("created_at"),
            updatedAt: try row.date("updated_at")
        )
    }

    func remove(sourceID: UUID) throws {
        try ensureMigrated()
        try connection.transaction {
            // FTS5 virtual tables do not participate in SQLite foreign-key
            // cascades. Remove their rows before the source cascade removes the
            // chunks they reference, so deleted source text is not retained.
            try connection.execute(
                """
                DELETE FROM chunks_fts
                WHERE rowid IN (
                    SELECT f.id
                    FROM chunks c
                    JOIN documents d ON d.id = c.document_id
                    JOIN chunks_fts_content f ON f.c0 = c.id
                    WHERE d.source_id = ?
                )
                """,
                [.text(sourceID.uuidString)]
            )
            // The source's vectors go first, in one range delete per index
            // identifier along `embeddings_identifier_source_index`: cheaper
            // than letting the chunk cascade find them one chunk at a time.
            let source: [SQLiteValue] = [.text(sourceID.uuidString)]
            try connection.execute(
                """
                DELETE FROM embeddings
                WHERE index_identifier IN (SELECT index_identifier FROM embedding_revisions WHERE source_id = ?)
                  AND source_id = ?
                """,
                source + source
            )
            try connection.execute("DELETE FROM sources WHERE id = ?", source)
            // Its change counters go last (the deletes above bumped them): the
            // in-memory index drops a source that has no counters.
            try connection.execute("DELETE FROM embedding_revisions WHERE source_id = ?", source)
        }
        storedFileFingerprints[sourceID] = nil
        Task { [vectorIndex] in await vectorIndex.forget(sourceID: sourceID) }
    }

    /// Removes every folder or Git document whose path names a credential
    /// file (`CredentialFiles`), with its chunks, keyword rows, vectors,
    /// graph facts and fingerprint, and every cached answer, which may
    /// quote one. Reads external IDs only; does nothing when none match.
    func removeCredentialDocuments() throws {
        try ensureMigrated()
        let kinds = [SourceConnectorKind.folder, .gitRepository].map { SQLiteValue.text($0.rawValue) }
        let sources = try connection.rows("SELECT id FROM sources WHERE kind IN (?, ?)", kinds).map { try $0.uuid("id") }
        for sourceID in sources {
            let documents = try connection.rows(
                "SELECT id, external_id FROM documents WHERE source_id = ?",
                [.text(sourceID.uuidString)]
            ).compactMap { row -> ExistingSourceDocument? in
                guard let path = CredentialFiles.filePath(ofExternalID: try row.text("external_id")),
                      CredentialFiles.isCredentialPath(path) else { return nil }
                return ExistingSourceDocument(
                    id: try row.text("id"), contentHash: "", createdAt: nil, modifiedAt: nil, metadata: [:]
                )
            }
            guard !documents.isEmpty else { continue }
            try atomically {
                try deleteSourceDocuments(documents)
                try saveFileFingerprints(
                    try fileFingerprints(sourceID: sourceID).filter { !CredentialFiles.isCredentialPath($0.key) },
                    sourceID: sourceID
                )
                if var health = try indexHealth(sourceID: sourceID) {
                    let counts = try sourceIndexCounts(sourceID: sourceID)
                    health.documentCount = counts.documentCount
                    health.chunkCount = counts.chunkCount
                    health.contentRevision = try sourceContentRevision(sourceID: sourceID)
                    try save(indexHealth: health)
                    if var record = try connectorRecord(id: sourceID) {
                        record.documentCount = counts.documentCount
                        try save(connectorRecord: record)
                    }
                }
                try connection.execute("DELETE FROM response_cache")
            }
        }
    }

    /// Those of `ids` that are a live chunk or document of `sourceIDs`.
    func indexItemIDs(_ ids: Set<UUID>, in sourceIDs: Set<UUID>) throws -> Set<UUID> {
        try ensureMigrated()
        let permitted = Set(sourceIDs.map(\.uuidString))
        var found = Set<UUID>()
        for id in ids {
            for table in ["chunks", "documents"] {
                guard let row = try connection.row(
                    "SELECT source_id FROM \(table) WHERE id = ? AND is_deleted = 0", [.text(id.uuidString)]
                ) else { continue }
                if permitted.contains(try row.text("source_id")) { found.insert(id) }
                break
            }
        }
        return found
    }

    func replace(
        document: StoredDocument,
        chunks: [StoredChunk],
        embeddings: [StoredEmbedding],
        failurePoint: DatabaseWriteFailurePoint? = nil
    ) throws {
        try ensureMigrated()
        try connection.transaction {
            let oldChunkIDs = try connection.rows("SELECT id FROM chunks WHERE document_id = ?", [.text(document.id.uuidString)])
                .compactMap { try? $0.text("id") }
            for chunkID in oldChunkIDs {
                try deleteGraphFacts(provenanceChunkID: chunkID)
                try deleteFTSRow(chunkID: chunkID)
            }
            try connection.execute("DELETE FROM chunks WHERE document_id = ?", [.text(document.id.uuidString)])

            // The caller split the document; it is stored as current for its
            // kind, as every other write does.
            let chunkerVersion = try chunker(forSourceID: document.sourceID).version
            try connection.execute(
                """
                INSERT INTO documents(id, source_id, external_id, title, text, source_label, content_hash, created_at, modified_at, is_deleted, metadata, chunker_version)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET source_id = excluded.source_id, external_id = excluded.external_id, title = excluded.title,
                    text = excluded.text, source_label = excluded.source_label, content_hash = excluded.content_hash,
                    created_at = excluded.created_at, modified_at = excluded.modified_at, is_deleted = excluded.is_deleted, metadata = excluded.metadata,
                    chunker_version = excluded.chunker_version
                """,
                document.bindings + [.integer(chunkerVersion)]
            )
            if failurePoint == .afterDocument { throw MacBrainDatabaseError.injectedFailure }

            for chunk in chunks {
                try connection.execute(
                    "INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, page_number, line_start, line_end, is_deleted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)",
                    chunk.bindings
                )
                try connection.execute(
                    Self.insertSearchRowSQL,
                    Self.searchRowBindings(for: chunk, document: document)
                )
            }
            for embedding in embeddings { try insert(embedding) }
        }
    }

    func replaceSourceDocuments(sourceID: UUID, documents: [StoredDocument]) throws {
        try ensureMigrated()
        try connection.transaction {
            try replaceSourceDocumentsInTransaction(sourceID: sourceID, documents: documents)
        }
    }

    /// Merges a connector batch without rebuilding its unchanged documents and
    /// FTS rows. Batched connectors call this for every changed page so their
    /// terminal page never has to rewrite an entire large source.
    func upsertSourceDocuments(sourceID: UUID, documents: [StoredDocument]) throws {
        try ensureMigrated()
        guard !documents.isEmpty else { return }
        try connection.transaction {
            let existingRows = try connection.rows(
                "SELECT id, external_id, content_hash, created_at, modified_at, metadata FROM documents WHERE source_id = ?",
                [.text(sourceID.uuidString)]
            )
            let existingByExternalID = Dictionary(
                uniqueKeysWithValues: try existingRows.map { row in
                    (try row.text("external_id"), ExistingSourceDocument(
                        id: try row.text("id"),
                        contentHash: try row.text("content_hash"),
                        createdAt: row.optionalDate("created_at"),
                        modifiedAt: row.optionalDate("modified_at"),
                        metadata: row.stringDictionary("metadata")
                    ))
                }
            )
            let changed = documents.filter { document in
                guard let existing = existingByExternalID[document.externalID] else { return true }
                return existing.contentHash != document.contentHash
                    || existing.createdAt != document.createdAt
                    || existing.modifiedAt != document.modifiedAt
                    || existing.metadata != document.metadata
            }

            let chunker = try chunker(forSourceID: sourceID)
            for document in changed {
                if let existing = existingByExternalID[document.externalID] {
                    let chunkIDs = try connection.rows("SELECT id FROM chunks WHERE document_id = ?", [.text(existing.id)])
                        .compactMap { try? $0.text("id") }
                    for chunkID in chunkIDs {
                        try deleteGraphFacts(provenanceChunkID: chunkID)
                        try deleteFTSRow(chunkID: chunkID)
                    }
                    try connection.execute("DELETE FROM documents WHERE id = ?", [.text(existing.id)])
                }

                try connection.execute(
                    Self.insertDocumentSQL,
                    document.bindings + [.integer(chunker.version)]
                )
                for chunk in chunker.chunks(for: document) {
                    try connection.execute(
                        "INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, page_number, line_start, line_end, is_deleted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)",
                        chunk.bindings
                    )
                    try connection.execute(
                        Self.insertSearchRowSQL,
                        Self.searchRowBindings(for: chunk, document: document)
                    )
                }
            }
        }
    }

    func document(id: UUID) throws -> StoredDocument? {
        try ensureMigrated()
        guard let row = try connection.row("SELECT id, source_id, external_id, title, text, source_label, content_hash, created_at, modified_at, is_deleted, metadata FROM documents WHERE id = ?", [.text(id.uuidString)]) else { return nil }
        return try StoredDocument(row: row)
    }

    /// The titles of the documents with these IDs, deleted or not, as
    /// `document(id:)` would give them, without reading their text.
    func documentTitles(ids: [UUID]) throws -> [UUID: String] {
        try ensureMigrated()
        var titles: [UUID: String] = [:]
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start..<min(start + Self.idBatchSize, ids.count)])
            start += batch.count
            for row in try connection.rows(
                "SELECT id, title FROM documents WHERE id IN (\(Array(repeating: "?", count: batch.count).joined(separator: ",")))",
                batch.map { .text($0.uuidString) }
            ) {
                titles[try row.uuid("id")] = try row.text("title")
            }
        }
        return titles
    }

    /// The documents with these IDs, deleted or not, as `document(id:)`
    /// would give them, in one read per batch of IDs.
    func storedDocuments(ids: [UUID]) throws -> [UUID: StoredDocument] {
        try ensureMigrated()
        var documents: [UUID: StoredDocument] = [:]
        let ids = Array(Set(ids))
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start..<min(start + Self.idBatchSize, ids.count)])
            start += batch.count
            for row in try connection.rows(
                """
                SELECT id, source_id, external_id, title, text, source_label, content_hash,
                       created_at, modified_at, is_deleted, metadata
                FROM documents WHERE id IN (\(Array(repeating: "?", count: batch.count).joined(separator: ",")))
                """,
                batch.map { .text($0.uuidString) }
            ) {
                let document = try StoredDocument(row: row)
                documents[document.id] = document
            }
        }
        return documents
    }

    /// The documents with these IDs, deleted or not, without their text:
    /// title, dates and metadata for ranking decisions made before any
    /// document is read whole.
    func documentHeaders(ids: [UUID]) throws -> [UUID: StoredDocument] {
        try ensureMigrated()
        var documents: [UUID: StoredDocument] = [:]
        let ids = Array(Set(ids))
        let decoder = JSONDecoder()
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start..<min(start + Self.idBatchSize, ids.count)])
            start += batch.count
            for row in try connection.rows(
                """
                SELECT id, source_id, external_id, title, source_label, content_hash,
                       created_at, modified_at, is_deleted, metadata
                FROM documents WHERE id IN (\(Array(repeating: "?", count: batch.count).joined(separator: ",")))
                """,
                batch.map { .text($0.uuidString) }
            ) {
                let document = try StoredDocument(candidateRow: row, decoder: decoder)
                documents[document.id] = document
            }
        }
        return documents
    }

    func documents(sourceID: UUID) throws -> [StoredDocument] {
        try ensureMigrated()
        return try connection.rows(
            """
            SELECT id, source_id, external_id, title, text, source_label, content_hash,
                   created_at, modified_at, is_deleted, metadata
            FROM documents
            WHERE source_id = ? AND is_deleted = 0
            ORDER BY external_id
            """,
            [.text(sourceID.uuidString)]
        ).map(StoredDocument.init(row:))
    }

    func documentCount(sourceIDs: Set<UUID>) throws -> Int {
        try ensureMigrated()
        guard !sourceIDs.isEmpty else { return 0 }
        let orderedSourceIDs = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let placeholders = Array(repeating: "?", count: orderedSourceIDs.count)
            .joined(separator: ",")
        return try connection.integer(
            "SELECT COUNT(*) FROM documents WHERE is_deleted = 0 AND source_id IN (\(placeholders))",
            orderedSourceIDs.map { .text($0.uuidString) }
        )
    }

    func documents(
        sourceIDs: Set<UUID>,
        ascending: Bool,
        limit: Int
    ) throws -> [StoredDocument] {
        try ensureMigrated()
        guard !sourceIDs.isEmpty else { return [] }
        let orderedSourceIDs = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let placeholders = Array(repeating: "?", count: orderedSourceIDs.count)
            .joined(separator: ",")
        let direction = ascending ? "ASC" : "DESC"
        let rows = try connection.rows(
            """
            SELECT id, source_id, external_id, title, text, source_label, content_hash,
                   created_at, modified_at, is_deleted, metadata
            FROM documents
            WHERE is_deleted = 0 AND source_id IN (\(placeholders))
            ORDER BY COALESCE(modified_at, created_at, 0) \(direction), external_id ASC
            LIMIT ?
            """,
            orderedSourceIDs.map { .text($0.uuidString) }
                + [.integer(min(max(limit, 1), 100))]
        )
        return try rows.map(StoredDocument.init(row:))
    }

    func documents(
        sourceIDs: Set<UUID>,
        metadataDateKey: String,
        after: Date?,
        metadataEquals: [String: String],
        ascending: Bool,
        limit: Int
    ) throws -> [StoredDocument] {
        try ensureMigrated()
        guard !sourceIDs.isEmpty else { return [] }
        guard Self.isSafeMetadataKey(metadataDateKey),
              metadataEquals.keys.allSatisfy(Self.isSafeMetadataKey) else {
            throw MacBrainDatabaseError.sqlite("A structured source query used an invalid metadata key.")
        }

        let orderedSourceIDs = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let placeholders = Array(repeating: "?", count: orderedSourceIDs.count)
            .joined(separator: ",")
        let datePath = "$.\(metadataDateKey)"
        let dateExpression = "json_extract(CAST(metadata AS TEXT), ?)"
        var predicates = [
            "is_deleted = 0",
            "source_id IN (\(placeholders))",
            "\(dateExpression) IS NOT NULL",
            "\(dateExpression) != ''",
        ]
        var bindings = orderedSourceIDs.map { SQLiteValue.text($0.uuidString) }
        bindings.append(.text(datePath))
        bindings.append(.text(datePath))
        if let after {
            predicates.append("\(dateExpression) > ?")
            bindings.append(.text(datePath))
            bindings.append(.text(after.ISO8601Format()))
        }
        for (key, value) in metadataEquals.sorted(by: { $0.key < $1.key }) {
            predicates.append("json_extract(CAST(metadata AS TEXT), ?) = ?")
            bindings.append(.text("$.\(key)"))
            bindings.append(.text(value))
        }
        let direction = ascending ? "ASC" : "DESC"
        bindings.append(.text(datePath))
        bindings.append(.integer(min(max(limit, 1), 100)))

        let rows = try connection.rows(
            """
            SELECT id, source_id, external_id, title, text, source_label, content_hash,
                   created_at, modified_at, is_deleted, metadata
            FROM documents
            WHERE \(predicates.joined(separator: " AND "))
            ORDER BY \(dateExpression) \(direction), external_id ASC
            LIMIT ?
            """,
            bindings
        )
        return try rows.map(StoredDocument.init(row:))
    }

    /// Every document of `sourceIDs` that passes the metadata conditions of
    /// `filter` (not its `refinements`), in the filter's order, with an
    /// empty text: names and "written by me" are decided on metadata, and
    /// only the documents a typed answer uses are read in full afterwards.
    /// A typed operation refines, counts and cuts this one list, so its count
    /// and its items come from one read.
    ///
    /// At most `limit` rows (never more than `structuredCandidateLimit`);
    /// `reachedLimit` says more rows matched than were returned.
    func structuredCandidates(
        sourceIDs: Set<UUID>,
        matching filter: StructuredDocumentFilter,
        limit: Int = structuredCandidateLimit
    ) throws -> (documents: [StoredDocument], reachedLimit: Bool) {
        try ensureMigrated()
        guard !sourceIDs.isEmpty else { return ([], false) }
        let boundedLimit = min(max(limit, 1), Self.structuredCandidateLimit)
        let (whereSQL, whereBindings) = try structuredWhere(sourceIDs: sourceIDs, filter: filter)
        let (orderSQL, orderBindings) = filter.sqlOrdering()
        // One row past the limit tells a cut list from a complete one.
        let rows = try connection.rows(
            """
            SELECT d.id AS id, d.source_id AS source_id, d.external_id AS external_id, d.title AS title,
                   d.source_label AS source_label,
                   d.content_hash AS content_hash, d.created_at AS created_at, d.modified_at AS modified_at,
                   d.is_deleted AS is_deleted, d.metadata AS metadata
            FROM documents d
            WHERE \(whereSQL)
            ORDER BY \(orderSQL)
            LIMIT ?
            """,
            whereBindings + orderBindings.map(SQLiteValue.text) + [.integer(boundedLimit + 1)]
        )
        let decoder = JSONDecoder()
        let documents = try rows.prefix(boundedLimit).map { try StoredDocument(candidateRow: $0, decoder: decoder) }
        return (documents, rows.count > boundedLimit)
    }

    static let structuredCandidateLimit = 100_000

    /// The first chunk of each of `documents`, in their order.
    func firstChunkIDs(ofDocuments documents: [UUID]) throws -> [UUID] {
        try ensureMigrated()
        return try documents.compactMap { document in
            let rows = try connection.rows(
                "SELECT id FROM chunks WHERE document_id = ? AND is_deleted = 0 ORDER BY start_offset ASC LIMIT 1",
                [.text(document.uuidString)]
            )
            return try rows.first.flatMap { try UUID(uuidString: $0.text("id")) }
        }
    }

    /// The chunks of documents dated inside `interval` that hold the most of
    /// `query`'s words, as keyword search matches them (title and metadata
    /// included): one chunk per document, best first, then newest first. On
    /// a busy day the record a question asks about is rarely among the
    /// newest few, which `firstChunkIDsOfDocuments` returns.
    ///
    /// - Parameter endKey: The metadata instant a lasting record ends at (an
    ///   event's `end`); it is dated on every day up to then.
    func chunkIDsOfDocuments(
        matching query: String,
        sourceIDs: Set<UUID>,
        datedIn interval: DateInterval,
        metadataDateKeys: [String],
        endKey: String? = nil,
        limit: Int
    ) throws -> [(id: UUID, words: Int)] {
        try ensureMigrated()
        let terms = LexicalQuery.terms(in: query)
        guard !sourceIDs.isEmpty, !terms.isEmpty, limit > 0, !metadataDateKeys.isEmpty else { return [] }
        guard (metadataDateKeys + [endKey].compactMap { $0 }).allSatisfy(Self.isSafeMetadataKey) else {
            throw MacBrainDatabaseError.sqlite("A dated evidence query used an invalid metadata key.")
        }
        let orderedSourceIDs = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let placeholders = Array(repeating: "?", count: orderedSourceIDs.count).joined(separator: ",")
        func value(_ key: String) -> String { "NULLIF(json_extract(CAST(d.metadata AS TEXT), '$.\(key)'), '')" }
        let keyed = metadataDateKeys.map(value)
        let instant = keyed.count == 1 ? keyed[0] : "COALESCE(\(keyed.joined(separator: ", ")))"
        let start = SQLiteValue.text(ConnectorMetadataDate.instantString(interval.start))
        let end = SQLiteValue.text(ConnectorMetadataDate.instantString(interval.end))
        let lasts = endKey.map { " OR (d.instant < ? AND \(value($0)) > ?)" } ?? ""
        let rows = try connection.rows(
            """
            SELECT f.id AS row, c.id AS id, c.document_id AS document_id
            FROM (
                SELECT id, external_id, metadata, \(instant) AS instant
                FROM documents d
                WHERE d.is_deleted = 0 AND d.source_id IN (\(placeholders))
            ) d
            JOIN chunks c ON c.document_id = d.id AND c.is_deleted = 0
            JOIN chunks_fts_content f ON f.c0 = c.id
            WHERE d.instant IS NOT NULL AND ((d.instant >= ? AND d.instant < ?)\(lasts))
            ORDER BY d.instant DESC, d.external_id ASC, c.start_offset ASC
            LIMIT ?
            """,
            orderedSourceIDs.map { .text($0.uuidString) } + [start, end] + (endKey == nil ? [] : [start, start])
                + [.integer(Self.maximumDatedChunksRead)]
        )
        guard !rows.isEmpty else { return [] }
        let rowIDs = try rows.map { try $0.integer("row") }
        let inRange = Set(rowIDs)
        var matched = [Int: Int]()
        for term in terms {
            let found = try connection.rows(
                "SELECT rowid AS row FROM chunks_fts WHERE chunks_fts MATCH ? AND rowid BETWEEN ? AND ?",
                [
                    .text(LexicalQuery.matchExpression(for: [term], requiringAllTerms: true)),
                    .integer(inRange.min() ?? 0), .integer(inRange.max() ?? 0),
                ]
            )
            for row in found {
                let id = try row.integer("row")
                if inRange.contains(id) { matched[id, default: 0] += 1 }
            }
        }
        var best = [String: (place: Int, count: Int)]()
        for (place, row) in rows.enumerated() {
            let count = matched[rowIDs[place]] ?? 0
            guard count > 0 else { continue }
            let document = try row.text("document_id")
            if let current = best[document], current.count >= count { continue }
            best[document] = (place, count)
        }
        return best.values
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.place < $1.place }
            .prefix(limit)
            .compactMap { best in
                (try? UUID(uuidString: rows[best.place].text("id")) ?? nil).map { (id: $0, words: best.count) }
            }
    }

    /// A week of a full mailbox and its chats; a longer range reads its
    /// newest part.
    private static let maximumDatedChunksRead = 4_000

    /// The first chunk of each live document of `sourceIDs` dated inside
    /// `interval`, newest first. A document's date is the first of
    /// `metadataDateKeys` it holds as a UTC instant (an event's start, a
    /// mail's sent date, a conversation's day, a reminder's due date, a
    /// note's modification). A document holding none is not dated: when it
    /// was indexed or modified is never its date. For a question bounded by a date of the user's time whose words no
    /// chunk shares ("What did we discuss last Tuesday?").
    func firstChunkIDsOfDocuments(
        sourceIDs: Set<UUID>,
        datedIn interval: DateInterval,
        metadataDateKeys: [String],
        limit: Int
    ) throws -> [UUID] {
        try ensureMigrated()
        guard !sourceIDs.isEmpty, limit > 0 else { return [] }
        guard metadataDateKeys.allSatisfy(Self.isSafeMetadataKey) else {
            throw MacBrainDatabaseError.sqlite("A dated evidence query used an invalid metadata key.")
        }
        let orderedSourceIDs = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let placeholders = Array(repeating: "?", count: orderedSourceIDs.count).joined(separator: ",")
        // Instants are ISO 8601 UTC text, which sorts as time does.
        let keyed = metadataDateKeys.map { "NULLIF(json_extract(CAST(d.metadata AS TEXT), '$.\($0)'), '')" }
        let instant = keyed.isEmpty ? "NULL" : keyed.count == 1 ? keyed[0] : "COALESCE(\(keyed.joined(separator: ", ")))"
        // A bare column next to MIN() comes from the row holding the minimum
        // (SQLite): the document's first chunk.
        let rows = try connection.rows(
            """
            SELECT id FROM (
                SELECT c.id AS id, MIN(c.start_offset) AS first_offset, d.sort_key AS sort_key, d.external_id AS external_id
                FROM (
                    SELECT id, external_id, \(instant) AS instant, \(instant) AS sort_key
                    FROM documents d
                    WHERE d.is_deleted = 0 AND d.source_id IN (\(placeholders))
                ) d
                JOIN chunks c ON c.document_id = d.id AND c.is_deleted = 0
                WHERE d.instant IS NOT NULL AND d.instant >= ? AND d.instant < ?
                GROUP BY d.id
            )
            ORDER BY sort_key DESC, external_id ASC
            LIMIT ?
            """,
            orderedSourceIDs.map { .text($0.uuidString) } + [
                .text(ConnectorMetadataDate.instantString(interval.start)),
                .text(ConnectorMetadataDate.instantString(interval.end)),
                .integer(limit),
            ]
        )
        return rows.compactMap { try? UUID(uuidString: $0.text("id")) ?? nil }
    }

    /// The user's own messages in the conversation documents with these IDs:
    /// occurrences of `StructuredDocumentFilter.myMessageMarker`, counted
    /// inside SQLite so no conversation text is loaded into memory.
    func messagesWrittenByMe(ids: [UUID]) throws -> Int {
        try ensureMigrated()
        let marker = StructuredDocumentFilter.myMessageMarker
        var total = 0
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start..<min(start + Self.idBatchSize, ids.count)])
            start += batch.count
            structuredTextReadObserver?(batch)
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            total += try connection.integer(
                """
                SELECT COALESCE(SUM((length(text) - length(replace(text, ?, ''))) / length(?)), 0)
                FROM documents WHERE is_deleted = 0 AND id IN (\(placeholders))
                """,
                [.text(marker), .text(marker)] + batch.map { .text($0.uuidString) }
            )
        }
        return total
    }

    private static let idBatchSize = 500

    /// Called with the IDs of documents whose text a typed answer reads
    /// (`documents(ids:)`, `messagesWrittenByMe(ids:)`). For tests that hold
    /// a question to reading only the documents it matched.
    private var structuredTextReadObserver: (@Sendable ([UUID]) -> Void)?
    /// `sourceSizes()`, with the change counters it was read at.
    private var cachedSourceSizes: (key: [Int], sizes: [UUID: SourceSize])?

    func observeStructuredTextReads(_ observer: (@Sendable ([UUID]) -> Void)?) {
        structuredTextReadObserver = observer
    }

    /// Live documents with these IDs, in the order given.
    func documents(ids: [UUID]) throws -> [StoredDocument] {
        try ensureMigrated()
        guard !ids.isEmpty else { return [] }
        structuredTextReadObserver?(ids)
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let rows = try connection.rows(
            """
            SELECT id, source_id, external_id, title, text, source_label, content_hash,
                   created_at, modified_at, is_deleted, metadata
            FROM documents WHERE is_deleted = 0 AND id IN (\(placeholders))
            """,
            ids.map { .text($0.uuidString) }
        )
        let byID = Dictionary(
            try rows.map(StoredDocument.init(row:)).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return ids.compactMap { byID[$0] }
    }

    private func structuredWhere(
        sourceIDs: Set<UUID>,
        filter: StructuredDocumentFilter
    ) throws -> (String, [SQLiteValue]) {
        guard filter.keys.allSatisfy(Self.isSafeMetadataKey) else {
            throw MacBrainDatabaseError.sqlite("A structured source query used an invalid metadata key.")
        }
        let orderedSourceIDs = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let placeholders = Array(repeating: "?", count: orderedSourceIDs.count).joined(separator: ",")
        let (conditions, bindings) = filter.sqlConditions()
        let sql = (["d.is_deleted = 0", "d.source_id IN (\(placeholders))"] + conditions)
            .joined(separator: " AND ")
        return (sql, orderedSourceIDs.map { .text($0.uuidString) } + bindings.map(SQLiteValue.text))
    }

    /// Keyword search that returns the chunks alone. With `matchAllTerms` a
    /// chunk must contain every significant term; without it this is
    /// `searchLexicalChunks` minus the scores.
    func searchChunks(
        matching query: String,
        limit: Int = 10,
        matchAllTerms: Bool = true,
        sourceIDs: Set<UUID>? = nil
    ) throws -> [StoredChunk] {
        guard matchAllTerms else {
            return try searchLexicalChunks(matching: query, limit: limit, sourceIDs: sourceIDs).map(\.chunk)
        }
        try ensureMigrated()
        if sourceIDs?.isEmpty == true { return [] }
        let terms = LexicalQuery.terms(in: query)
        guard !terms.isEmpty else { return [] }
        return try lexicalChunkMatches(
            terms: terms,
            requiringAllTerms: true,
            limit: limit,
            sourceIDs: sourceIDs
        ).map(\.chunk)
    }

    /// Ranked keyword search. Chunks containing every significant term of
    /// `query` come first; when fewer than
    /// `LexicalQuery.minimumAllTermsMatches` exist, chunks containing any term
    /// follow. Both groups are ordered by field-weighted BM25, best first.
    /// `sourceIDs` restricts the search to those sources; `nil` searches all.
    func searchLexicalChunks(
        matching query: String,
        limit: Int = 10,
        sourceIDs: Set<UUID>? = nil
    ) throws -> [LexicalChunkMatch] {
        try ensureMigrated()
        if sourceIDs?.isEmpty == true { return [] }
        let terms = LexicalQuery.terms(in: query)
        guard !terms.isEmpty, limit > 0 else { return [] }

        var matches = try lexicalChunkMatches(
            terms: terms,
            requiringAllTerms: true,
            limit: limit,
            sourceIDs: sourceIDs
        )
        guard terms.count > 1, matches.count < min(limit, LexicalQuery.minimumAllTermsMatches) else {
            return matches
        }
        let alreadyMatched = Set(matches.map(\.chunk.id))
        let partial = try lexicalChunkMatches(
            terms: terms,
            requiringAllTerms: false,
            limit: limit,
            sourceIDs: sourceIDs
        ).filter { !alreadyMatched.contains($0.chunk.id) }
        matches.append(contentsOf: partial.prefix(limit - matches.count))
        return matches
    }

    /// Ranked keyword search kept apart per group of sources (connector
    /// kinds): the best `limit` matches of each group, with the rule of
    /// `searchLexicalChunks` (every term first, then any term when fewer
    /// than `LexicalQuery.minimumAllTermsMatches` hold them all) applied
    /// within each group. Scores are those of the global search, so they
    /// compare with it. All groups are ranked in one pass over the search
    /// index that scores only the chunks of the given sources, so this is
    /// meant for groups that are small next to the index. A group with no
    /// match is left out of the result.
    func searchLexicalChunks(
        matching query: String,
        limit: Int,
        groups: [String: Set<UUID>]
    ) throws -> [String: [LexicalChunkMatch]] {
        try ensureMigrated()
        let groups = groups.filter { !$0.value.isEmpty }
        let terms = LexicalQuery.terms(in: query)
        guard !terms.isEmpty, limit > 0, !groups.isEmpty else { return [:] }
        var result = try groupedLexicalChunkMatches(terms: terms, requiringAllTerms: true, limit: limit, groups: groups)
        if terms.count > 1 {
            let wanting = groups.filter { (result[$0.key]?.count ?? 0) < min(limit, LexicalQuery.minimumAllTermsMatches) }
            if !wanting.isEmpty {
                let partial = try groupedLexicalChunkMatches(terms: terms, requiringAllTerms: false, limit: limit, groups: wanting)
                for (name, extra) in partial {
                    var matches = result[name] ?? []
                    let alreadyMatched = Set(matches.map(\.chunk.id))
                    matches.append(contentsOf: extra.filter { !alreadyMatched.contains($0.chunk.id) }.prefix(limit - matches.count))
                    result[name] = matches
                }
            }
        }
        return result.filter { !$0.value.isEmpty }
    }

    /// One pass of `searchLexicalChunks(matching:limit:groups:)` for one
    /// match expression.
    ///
    /// Only matches in the groups' sources are scored, and they are ranked
    /// within their group inside SQLite, so at most `limit` rows of each
    /// group reach Swift. How a match is tied to its group depends on how
    /// many rows match in the whole index, counted up to the bound
    /// max(64, a quarter of the groups' live chunks): at or under it, each
    /// match is joined to its chunk on its own; over it, the groups' search
    /// rows are resolved once, through covering indexes, into a table the
    /// matches are joined against. At the bound the two cost about the same.
    /// The kept rows' chunks and column matches are then read in one query
    /// each for all groups.
    private func groupedLexicalChunkMatches(
        terms: [String],
        requiringAllTerms: Bool,
        limit: Int,
        groups: [String: Set<UUID>]
    ) throws -> [String: [LexicalChunkMatch]] {
        let expression = LexicalQuery.matchExpression(for: terms, requiringAllTerms: requiringAllTerms)
        var groupOfSource: [UUID: String] = [:]
        for (name, sourceIDs) in groups {
            for sourceID in sourceIDs { groupOfSource[sourceID] = name }
        }
        let orderedSources = groupOfSource.keys.sorted { $0.uuidString < $1.uuidString }
        guard !orderedSources.isEmpty else { return [:] }
        let sourceBindings = orderedSources.map { SQLiteValue.text($0.uuidString) }
        let placeholders = Array(repeating: "?", count: sourceBindings.count).joined(separator: ",")
        let score = connection.hasLexicalRankFunction
            ? LexicalRankFunction.scoreExpression
            : LexicalRankFunction.builtInScoreExpression
        // Each group is a number in SQL.
        let names = groups.keys.sorted()
        let groupIndex = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        let groupCase = "CASE c.source_id " + Array(repeating: "WHEN ? THEN ?", count: orderedSources.count).joined(separator: " ") + " END"
        let groupBindings = orderedSources.flatMap { sourceID -> [SQLiteValue] in
            [.text(sourceID.uuidString), .integer(groupIndex[groupOfSource[sourceID] ?? ""] ?? -1)]
        }

        let sizes = try sourceSizes()
        let groupChunks = orderedSources.reduce(0) { $0 + (sizes[$1]?.chunkCount ?? 0) }
        let matchBound = max(64, groupChunks / 4)
        let matchCount = try connection.integer(
            "SELECT COUNT(*) FROM (SELECT rowid FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT ?)",
            [.text(expression), .integer(matchBound + 1)]
        )
        guard matchCount > 0 else { return [:] }
        let permitted: String
        let scored: String
        let bindings: [SQLiteValue]
        if matchCount <= matchBound {
            permitted = ""
            scored = """
                SELECT chunks_fts.rowid AS search_rowid, \(score) AS lexical_score, \(groupCase) AS group_index
                FROM chunks_fts
                CROSS JOIN chunks_fts_content f ON f.id = chunks_fts.rowid
                CROSS JOIN chunks c ON c.id = f.c0
                WHERE chunks_fts MATCH ? AND c.source_id IN (\(placeholders)) AND c.is_deleted = 0
                """
            bindings = groupBindings + [.text(expression)] + sourceBindings
        } else {
            permitted = """
                WITH permitted(search_rowid, group_index) AS MATERIALIZED (
                    SELECT f.id, \(groupCase)
                    FROM chunks c
                    CROSS JOIN chunks_fts_content f ON f.c0 = c.id
                    WHERE c.source_id IN (\(placeholders)) AND c.is_deleted = 0
                )

                """
            scored = """
                SELECT chunks_fts.rowid AS search_rowid, \(score) AS lexical_score, p.group_index AS group_index
                FROM chunks_fts
                CROSS JOIN permitted p ON p.search_rowid = chunks_fts.rowid
                WHERE chunks_fts MATCH ?
                """
            bindings = groupBindings + sourceBindings + [.text(expression)]
        }
        // Ranked as `rankedSearchRows` ranks: score, then search row.
        var rowsByGroup: [String: [(rowID: Int, score: Double)]] = [:]
        for row in try connection.rows(
            permitted + """
            SELECT search_rowid, lexical_score, group_index
            FROM (
                SELECT search_rowid, lexical_score, group_index,
                       ROW_NUMBER() OVER (PARTITION BY group_index ORDER BY lexical_score DESC, search_rowid) AS group_rank
                FROM (\(scored))
            )
            WHERE group_rank <= ?
            """,
            bindings + [.integer(limit)]
        ) {
            let index = try row.integer("group_index")
            guard names.indices.contains(index) else { continue }
            rowsByGroup[names[index], default: []].append((try row.integer("search_rowid"), try row.double("lexical_score")))
        }
        let rowIDs = rowsByGroup.values.flatMap { $0.map(\.rowID) }
        guard !rowIDs.isEmpty else { return [:] }
        // The chunks, and their column matches, of every group's rows in
        // one read each. The `+` scans the matches once instead of probing
        // the search index once per row.
        let chunksByRowID = try permittedChunks(searchRowIDs: rowIDs, sourceBindings: sourceBindings)
        var columnsByRowID: [Int: LexicalColumnMatches]?
        if connection.hasLexicalRankFunction {
            var columns: [Int: LexicalColumnMatches] = [:]
            for row in try connection.rows(
                """
                SELECT rowid AS search_rowid, \(LexicalRankFunction.columnsExpression) AS lexical_columns
                FROM chunks_fts
                WHERE chunks_fts MATCH ? AND +rowid IN (\(Array(repeating: "?", count: rowIDs.count).joined(separator: ",")))
                """,
                [.text(expression)] + rowIDs.map(SQLiteValue.integer)
            ) {
                columns[try row.integer("search_rowid")] = LexicalRankFunction.columnMatches(
                    packed: try row.integer("lexical_columns")
                )
            }
            columnsByRowID = columns
        }
        var result: [String: [LexicalChunkMatch]] = [:]
        for (name, rows) in rowsByGroup {
            let ranked = rows.sorted { $0.score != $1.score ? $0.score > $1.score : $0.rowID < $1.rowID }
            result[name] = try lexicalMatches(
                ranked: ranked,
                chunksByRowID: chunksByRowID,
                expression: expression,
                termCount: terms.count,
                requiringAllTerms: requiringAllTerms,
                limit: limit,
                columnsByRowID: columnsByRowID
            )
        }
        return result
    }

    /// The connector kind and live chunk count of every source, to size
    /// searches kept apart per kind. Re-read once this connection has
    /// written or another one has committed since the last read.
    func sourceSizes() throws -> [UUID: SourceSize] {
        try ensureMigrated()
        let key = [
            try connection.integer("SELECT total_changes()"),
            try connection.integer("PRAGMA data_version")
        ]
        if let cachedSourceSizes, cachedSourceSizes.key == key { return cachedSourceSizes.sizes }
        var counts: [UUID: Int] = [:]
        for row in try connection.rows(
            "SELECT source_id, COUNT(*) AS chunk_count FROM chunks WHERE is_deleted = 0 GROUP BY source_id"
        ) {
            counts[try row.uuid("source_id")] = try row.integer("chunk_count")
        }
        var sizes: [UUID: SourceSize] = [:]
        for row in try connection.rows("SELECT id, kind FROM sources") {
            let id = try row.uuid("id")
            sizes[id] = SourceSize(kind: try row.text("kind"), chunkCount: counts[id] ?? 0)
        }
        cachedSourceSizes = (key, sizes)
        return sizes
    }

    /// Documents owning the best keyword matches, best first, with the same
    /// all-terms-then-any-term rule as `searchLexicalChunks`.
    func searchDocuments(
        matching query: String,
        limit: Int = 5,
        sourceIDs: Set<UUID>? = nil
    ) throws -> [StoredDocument] {
        guard limit > 0 else { return [] }
        // A document can own several of the best chunks, so more chunks than
        // documents are requested before they are collapsed.
        let matches = try searchLexicalChunks(matching: query, limit: limit * 4, sourceIDs: sourceIDs)
        var seen = Set<UUID>()
        var documents: [StoredDocument] = []
        for match in matches where seen.insert(match.chunk.documentID).inserted {
            guard let document = try document(id: match.chunk.documentID), !document.isDeleted else {
                continue
            }
            documents.append(document)
            if documents.count == limit { break }
        }
        return documents
    }

    /// Ranked keyword search for chunks that hold every significant word of
    /// `required` and at least one of `anyOf`, best first by the same
    /// field-weighted BM25 as `searchLexicalChunks`. The copies of one
    /// recurring mail share their subject's words; this finds the ones
    /// whose text holds a word of the question the subject does not
    /// (`HybridEvidenceRetriever.probeRecurringInstances`). `sourceIDs`
    /// restricts the search to those sources; `nil` searches all. Empty
    /// when either list has no significant word.
    func searchLexicalChunks(
        requiring required: String,
        anyOf optional: String,
        limit: Int,
        sourceIDs: Set<UUID>? = nil
    ) throws -> [LexicalChunkMatch] {
        try ensureMigrated()
        if sourceIDs?.isEmpty == true { return [] }
        let requiredTerms = LexicalQuery.terms(in: required)
        let optionalTerms = LexicalQuery.terms(in: optional)
        guard !requiredTerms.isEmpty, !optionalTerms.isEmpty, limit > 0 else { return [] }
        let expression = LexicalQuery.matchExpression(for: requiredTerms, requiringAllTerms: true)
            + " AND (" + LexicalQuery.matchExpression(for: optionalTerms, requiringAllTerms: false) + ")"
        return try lexicalChunkMatches(
            expression: expression,
            termCount: requiredTerms.count + optionalTerms.count,
            requiringAllTerms: false,
            limit: limit,
            sourceIDs: sourceIDs
        )
    }

    /// The first matching chunk of each of the newest documents of
    /// `sourceIDs` whose sender holds one of the addresses `senders` and
    /// whose metadata (`LexicalIndexFields.meta`: sender, recipients, …)
    /// holds every one of `terms`, newest first.
    ///
    /// Reads every match's document date, so a set of words that more than
    /// `maximumMatchesDated` chunks hold (they name nothing in particular)
    /// gives nothing.
    func newestChunks(
        holding terms: [String],
        senders: Set<String>,
        limit: Int,
        sourceIDs: Set<UUID>
    ) throws -> [StoredChunk] {
        try ensureMigrated()
        guard !terms.isEmpty, !sourceIDs.isEmpty, limit > 0, !senders.isEmpty else { return [] }
        let expression = "{meta} : (" + LexicalQuery.matchExpression(for: terms, requiringAllTerms: true) + ")"
        let count = try connection.integer(
            "SELECT COUNT(*) FROM (SELECT rowid FROM chunks_fts WHERE chunks_fts MATCH ? LIMIT ?)",
            [.text(expression), .integer(Self.maximumMatchesDated + 1)]
        )
        guard count > 0, count <= Self.maximumMatchesDated else { return [] }
        let orderedSources = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let orderedSenders = senders.sorted()
        let senderClause = orderedSenders.map { _ in
            "instr(lower(COALESCE(json_extract(CAST(d.metadata AS TEXT), '$.sender'), '')), ?) > 0"
        }.joined(separator: " OR ")
        var seen = Set<UUID>()
        return Array(try connection.rows(
            """
            SELECT c.id, c.document_id, c.source_id, c.text, c.start_offset, c.end_offset,
                   c.page_number, c.line_start, c.line_end
            FROM chunks_fts
            CROSS JOIN chunks_fts_content f ON f.id = chunks_fts.rowid
            CROSS JOIN chunks c ON c.id = f.c0
            CROSS JOIN documents d ON d.id = c.document_id
            WHERE chunks_fts MATCH ? AND c.is_deleted = 0 AND d.is_deleted = 0
              AND c.source_id IN (\(Array(repeating: "?", count: orderedSources.count).joined(separator: ","))) AND (\(senderClause))
            ORDER BY COALESCE(d.modified_at, d.created_at, 0) DESC, d.external_id, c.start_offset
            LIMIT ?
            """,
            [.text(expression)] + orderedSources.map { .text($0.uuidString) } + orderedSenders.map { .text($0) }
                + [.integer(limit * Self.chunksReadPerDocument)]
        ).map(StoredChunk.init(row:)).filter { seen.insert($0.documentID).inserted }.prefix(limit))
    }

    private static let maximumMatchesDated = 5_000
    private static let chunksReadPerDocument = 4

    /// The user's own mail addresses, as the mail of `sourceIDs` shows them:
    /// the senders of the Sent mailbox. Some accounts keep sent mail with
    /// the rest (Gmail's All Mail); there they are the address most mail is
    /// addressed to, with every other one that gets at least a quarter as
    /// much, if mail was also sent from it. Kept until the index changes.
    func ownMailAddresses(sourceIDs: Set<UUID>) throws -> Set<String> {
        try ensureMigrated()
        guard !sourceIDs.isEmpty else { return [] }
        let key = [try connection.integer("SELECT total_changes()"), try connection.integer("PRAGMA data_version")]
        if let cachedOwnMailAddresses, cachedOwnMailAddresses.key == key, cachedOwnMailAddresses.sourceIDs == sourceIDs {
            return cachedOwnMailAddresses.addresses
        }
        let sources = sourceIDs.sorted { $0.uuidString < $1.uuidString }.map { SQLiteValue.text($0.uuidString) }
        let placeholders = Array(repeating: "?", count: sources.count).joined(separator: ",")
        func counts(_ field: String, where condition: String = "") throws -> [String: Int] {
            var counts = [String: Int]()
            for row in try connection.rows(
                """
                SELECT lower(COALESCE(json_extract(CAST(metadata AS TEXT), '$.\(field)'), '')) AS people, COUNT(*) AS mails
                FROM documents WHERE is_deleted = 0 AND source_id IN (\(placeholders))\(condition)
                GROUP BY people
                """,
                sources
            ) {
                let mails = try row.integer("mails")
                for address in Self.mailAddresses(in: try row.text("people")) { counts[address, default: 0] += mails }
            }
            return counts
        }
        var own = Set(try counts("sender", where: " AND json_extract(CAST(metadata AS TEXT), '$.mailboxKind') = 'sent'").keys)
        if own.isEmpty {
            let received = try counts("recipients")
            let most = received.values.max() ?? 0
            let senders = try counts("sender")
            own = Set(received.filter { $0.value * 4 >= most && senders[$0.key] != nil }.keys)
        }
        cachedOwnMailAddresses = (key, sourceIDs, own)
        return own
    }

    private static func mailAddresses(in line: String) -> Set<String> {
        Set(line.split { $0.isWhitespace || "<>,;\"()".contains($0) }.filter { $0.contains("@") }.map(String.init))
    }

    private var cachedOwnMailAddresses: (key: [Int], sourceIDs: Set<UUID>, addresses: Set<String>)?

    private func lexicalChunkMatches(
        terms: [String],
        requiringAllTerms: Bool,
        limit: Int,
        sourceIDs: Set<UUID>?
    ) throws -> [LexicalChunkMatch] {
        try lexicalChunkMatches(
            expression: LexicalQuery.matchExpression(for: terms, requiringAllTerms: requiringAllTerms),
            termCount: terms.count,
            requiringAllTerms: requiringAllTerms,
            limit: limit,
            sourceIDs: sourceIDs
        )
    }

    private func lexicalChunkMatches(
        expression: String,
        termCount: Int,
        requiringAllTerms: Bool,
        limit: Int,
        sourceIDs: Set<UUID>?
    ) throws -> [LexicalChunkMatch] {
        let sourceBindings = (sourceIDs?.sorted { $0.uuidString < $1.uuidString } ?? [])
            .map { SQLiteValue.text($0.uuidString) }

        // A common word can match most of a large index, and every match is
        // scored. Ranking therefore reads the search index only, and chunk
        // rows are loaded for the few matches that are kept. With a source
        // restriction, the best matches overall are tried first: usually
        // enough of them are permitted.
        let shortlistLimit = sourceBindings.isEmpty ? limit : max(limit * 4, 64)
        var ranked = try rankedSearchRows(matching: expression, inSources: [], limit: shortlistLimit)
        var chunksByRowID = try permittedChunks(searchRowIDs: ranked.map(\.rowID), sourceBindings: sourceBindings)
        if chunksByRowID.count < limit, ranked.count == shortlistLimit, !sourceBindings.isEmpty {
            // Most of the best matches belong to other sources and more
            // matches exist, so rank the permitted sources alone.
            ranked = try rankedSearchRows(matching: expression, inSources: sourceBindings, limit: limit)
            chunksByRowID = try permittedChunks(searchRowIDs: ranked.map(\.rowID), sourceBindings: sourceBindings)
        }
        return try lexicalMatches(
            ranked: ranked,
            chunksByRowID: chunksByRowID,
            expression: expression,
            termCount: termCount,
            requiringAllTerms: requiringAllTerms,
            limit: limit
        )
    }

    /// Keyword matches of ranked search rows whose chunks were loaded (and
    /// so permitted), best first, with each kept row's column matches
    /// (read here unless `knownColumns` holds them).
    private func lexicalMatches(
        ranked: [(rowID: Int, score: Double)],
        chunksByRowID: [Int: StoredChunk],
        expression: String,
        termCount: Int,
        requiringAllTerms: Bool,
        limit: Int,
        columnsByRowID knownColumns: [Int: LexicalColumnMatches]? = nil
    ) throws -> [LexicalChunkMatch] {
        var kept = Array(ranked.filter { chunksByRowID[$0.rowID] != nil }.prefix(limit))
        guard !kept.isEmpty else { return [] }
        // Chunks of one document often tie, for example when only its title
        // matched. Tied chunks are returned in reading order, documents in
        // the order the index holds them.
        var firstRowIDByDocument: [UUID: Int] = [:]
        for row in kept {
            guard let documentID = chunksByRowID[row.rowID]?.documentID else { continue }
            firstRowIDByDocument[documentID] = min(firstRowIDByDocument[documentID] ?? row.rowID, row.rowID)
        }
        var tieOrderByRowID: [Int: [Int]] = [:]
        for row in kept {
            guard let chunk = chunksByRowID[row.rowID] else { continue }
            tieOrderByRowID[row.rowID] = [firstRowIDByDocument[chunk.documentID] ?? row.rowID, chunk.startOffset, row.rowID]
        }
        let tieOrder = tieOrderByRowID
        kept.sort { first, second in
            first.score != second.score
                ? first.score > second.score
                : (tieOrder[first.rowID] ?? []).lexicographicallyPrecedes(tieOrder[second.rowID] ?? [])
        }

        var columnsByRowID: [Int: LexicalColumnMatches] = knownColumns ?? [:]
        if knownColumns == nil, connection.hasLexicalRankFunction {
            for row in try connection.rows(
                """
                SELECT rowid AS search_rowid, \(LexicalRankFunction.columnsExpression) AS lexical_columns
                FROM chunks_fts
                WHERE chunks_fts MATCH ? AND rowid IN (\(Array(repeating: "?", count: kept.count).joined(separator: ",")))
                """,
                [.text(expression)] + kept.map { .integer($0.rowID) }
            ) {
                columnsByRowID[try row.integer("search_rowid")] = LexicalRankFunction.columnMatches(
                    packed: try row.integer("lexical_columns")
                )
            }
        }
        return kept.compactMap { row in
            guard let chunk = chunksByRowID[row.rowID] else { return nil }
            let columns = columnsByRowID[row.rowID]
            return LexicalChunkMatch(
                chunk: chunk,
                bm25: max(0, row.score),
                scorer: connection.hasLexicalRankFunction ? .bm25f : .builtInBM25,
                queryTermCount: termCount,
                matchedAllTerms: requiringAllTerms || columns?.matchedTerms == termCount,
                columns: columns
            )
        }
    }

    /// The best-scoring `chunks_fts` rows for a match expression, read from
    /// the search index alone. `inSources` narrows the ranking to those
    /// sources by resolving them to search rows once, through covering
    /// indexes; the `+` keeps FTS5 scanning its matches in one pass instead
    /// of being probed once per permitted row, and `CROSS JOIN` keeps that
    /// resolution starting from the sources.
    private func rankedSearchRows(
        matching expression: String,
        inSources sourceBindings: [SQLiteValue],
        limit: Int
    ) throws -> [(rowID: Int, score: Double)] {
        let score = connection.hasLexicalRankFunction
            ? LexicalRankFunction.scoreExpression
            : LexicalRankFunction.builtInScoreExpression
        let sourceClause = sourceBindings.isEmpty ? "" : """
             AND +rowid IN (
                SELECT f.id
                FROM chunks c
                CROSS JOIN chunks_fts_content f ON f.c0 = c.id
                WHERE c.source_id IN (\(Array(repeating: "?", count: sourceBindings.count).joined(separator: ",")))
            )
            """
        return try connection.rows(
            """
            SELECT rowid AS search_rowid, \(score) AS lexical_score
            FROM chunks_fts
            WHERE chunks_fts MATCH ?\(sourceClause)
            ORDER BY lexical_score DESC, rowid
            LIMIT ?
            """,
            [.text(expression)] + sourceBindings + [.integer(limit)]
        ).map { (try $0.integer("search_rowid"), try $0.double("lexical_score")) }
    }

    /// The chunks behind `chunks_fts` rows, keyed by search row. This is the
    /// check that decides what a search may return: it applies the source
    /// restriction and leaves out deleted chunks. `CROSS JOIN` fixes the join
    /// order, so the handful of search rows drives the lookup rather than
    /// every chunk of the permitted sources.
    private func permittedChunks(
        searchRowIDs: [Int],
        sourceBindings: [SQLiteValue]
    ) throws -> [Int: StoredChunk] {
        guard !searchRowIDs.isEmpty else { return [:] }
        let sourceClause = sourceBindings.isEmpty
            ? ""
            : " AND c.source_id IN (\(Array(repeating: "?", count: sourceBindings.count).joined(separator: ",")))"
        var chunks: [Int: StoredChunk] = [:]
        for row in try connection.rows(
            """
            SELECT f.id AS search_rowid, c.id, c.document_id, c.source_id, c.text, c.start_offset, c.end_offset,
                   c.page_number, c.line_start, c.line_end
            FROM chunks_fts_content f
            CROSS JOIN chunks c ON c.id = f.c0
            WHERE f.id IN (\(Array(repeating: "?", count: searchRowIDs.count).joined(separator: ",")))
              AND c.is_deleted = 0\(sourceClause)
            """,
            searchRowIDs.map(SQLiteValue.integer) + sourceBindings
        ) {
            chunks[try row.integer("search_rowid")] = try StoredChunk(row: row)
        }
        return chunks
    }

    func upsert(_ embedding: StoredEmbedding) throws {
        try ensureMigrated()
        try connection.transaction {
            try insert(embedding)
        }
    }

    func nearest(to vector: [Float], indexIdentifier: String, limit: Int) async throws -> [UUID] {
        try await nearestChunkMatches(to: vector, indexIdentifier: indexIdentifier, limit: limit).matches.map(\.chunk.id)
    }

    func nearestChunks(
        to vector: [Float],
        indexIdentifier: String,
        limit: Int,
        sourceIDs: Set<UUID>? = nil
    ) async throws -> [StoredChunk] {
        try await nearestChunkMatches(
            to: vector,
            indexIdentifier: indexIdentifier,
            limit: limit,
            sourceIDs: sourceIDs
        ).matches.map(\.chunk)
    }

    /// Vector search with a prepared question (`EmbeddingQuery`).
    func nearestChunkMatches(
        to query: EmbeddingQuery,
        limit: Int,
        sourceIDs: Set<UUID>? = nil,
        groups: [UUID: String] = [:],
        groupLimit: Int = 0
    ) async throws -> VectorSearchResult {
        try await nearestChunkMatches(
            to: query.vector,
            indexIdentifier: query.indexIdentifier,
            limit: limit,
            sourceIDs: sourceIDs,
            groups: groups,
            groupLimit: groupLimit
        )
    }

    /// Vector search: the live chunks whose stored vectors are closest to
    /// `vector`, best first, each with its raw cosine similarity, and which
    /// sources were searched, are still loading, or were left out.
    ///
    /// Only vectors stored under `indexIdentifier` (see `EmbeddingQuery`)
    /// and with the query's dimension are compared, and only those of
    /// `sourceIDs` when it is given. The scoring runs in
    /// `EmbeddingVectorIndex`, so this actor is free while it does. A failure
    /// inside the vector index is reported as `failed`, not thrown; only this
    /// database's own reads throw.
    ///
    /// With `groups` (source to group name) the same pass also returns the
    /// `groupLimit` closest live chunks of each group (`groupMatches`).
    func nearestChunkMatches(
        to vector: [Float],
        indexIdentifier: String,
        limit: Int,
        sourceIDs: Set<UUID>? = nil,
        groups: [UUID: String] = [:],
        groupLimit: Int = 0
    ) async throws -> VectorSearchResult {
        try ensureMigrated()
        guard limit > 0, !vector.isEmpty, sourceIDs?.isEmpty != true else { return VectorSearchResult() }
        let search: EmbeddingVectorIndex.SearchResult
        do {
            // A cached source can be a few writes behind while it is being
            // brought up to date, and its deleted chunks are dropped below,
            // so a few more are asked for than are returned.
            search = try await vectorIndex.nearest(
                to: vector,
                indexIdentifier: indexIdentifier,
                sourceIDs: sourceIDs,
                limit: limit + max(limit, 8),
                groups: groups,
                groupLimit: groupLimit > 0 ? groupLimit + max(groupLimit, 8) : 0,
                from: self
            )
        } catch {
            logger.notice("Vector search failed in the vector index; keyword results stand alone")
            return VectorSearchResult(failed: true)
        }
        return try vectorSearchResult(search, limit: limit, groupLimit: groupLimit, sourceIDs: sourceIDs)
    }

    /// The change counters of every source under every vector index
    /// identifier, for `nearestChunkMatches(to:revisions:limit:sourceIDs:groups:groupLimit:)`.
    /// The table holds one small row per source and identifier.
    func embeddingRevisionsByIdentifier() throws -> [String: [UUID: EmbeddingRevision]] {
        try ensureMigrated()
        var revisions: [String: [UUID: EmbeddingRevision]] = [:]
        for row in try connection.rows(
            "SELECT index_identifier, source_id, revision, removals, rewrites FROM embedding_revisions"
        ) {
            revisions[try row.text("index_identifier"), default: [:]][try row.uuid("source_id")] = EmbeddingRevision(
                revision: try row.integer("revision"),
                removals: try row.integer("removals"),
                rewrites: try row.integer("rewrites")
            )
        }
        return revisions
    }

    /// Vector search, as `nearestChunkMatches(to:limit:sourceIDs:groups:groupLimit:)`,
    /// with change counters read beforehand (`embeddingRevisionsByIdentifier`,
    /// typically while the question was embedded).
    ///
    /// It does not start on this actor: the scoring runs in
    /// `EmbeddingVectorIndex` at once, beside whatever this actor is doing
    /// (a search's keyword lists), and only the check of the hits, that
    /// their chunks are live and inside `sourceIDs`, runs here. A source
    /// whose vectors changed since the counters were read is searched as it
    /// was then, or as a later search left it cached.
    nonisolated func nearestChunkMatches(
        to query: EmbeddingQuery,
        revisions: [String: [UUID: EmbeddingRevision]],
        limit: Int,
        sourceIDs: Set<UUID>? = nil,
        groups: [UUID: String] = [:],
        groupLimit: Int = 0
    ) async throws -> VectorSearchResult {
        guard limit > 0, !query.vector.isEmpty, sourceIDs?.isEmpty != true else { return VectorSearchResult() }
        let search: EmbeddingVectorIndex.SearchResult
        do {
            search = try await vectorIndex.nearest(
                to: query.vector,
                indexIdentifier: query.indexIdentifier,
                sourceIDs: sourceIDs,
                limit: limit + max(limit, 8),
                groups: groups,
                groupLimit: groupLimit > 0 ? groupLimit + max(groupLimit, 8) : 0,
                revisions: revisions[query.indexIdentifier] ?? [:],
                from: self
            )
        } catch {
            logger.notice("Vector search failed in the vector index; keyword results stand alone")
            return VectorSearchResult(failed: true)
        }
        return try await vectorSearchResult(search, limit: limit, groupLimit: groupLimit, sourceIDs: sourceIDs)
    }

    /// The hits of one vector search whose chunks are live and inside
    /// `sourceIDs`, best first.
    private func vectorSearchResult(
        _ search: EmbeddingVectorIndex.SearchResult,
        limit: Int,
        groupLimit: Int,
        sourceIDs: Set<UUID>?
    ) throws -> VectorSearchResult {
        try ensureMigrated()
        // The chunk rows decide what is still live and still inside the
        // requested sources.
        var hitIDs = Set(search.hits.map(\.chunkID))
        var orderedIDs = search.hits.map(\.chunkID)
        for hits in search.groupHits.values {
            for hit in hits where hitIDs.insert(hit.chunkID).inserted {
                orderedIDs.append(hit.chunkID)
            }
        }
        let chunks = try liveChunks(ids: orderedIDs, sourceIDs: sourceIDs)
        func live(_ hits: [VectorSearchHit], limit: Int) -> [VectorChunkMatch] {
            Array(hits.compactMap { hit in
                chunks[hit.chunkID].map { VectorChunkMatch(chunk: $0, cosineSimilarity: hit.cosineSimilarity) }
            }.prefix(limit))
        }
        return VectorSearchResult(
            matches: live(search.hits, limit: limit),
            groupMatches: search.groupHits.mapValues { live($0, limit: groupLimit) }.filter { !$0.value.isEmpty },
            searchedSourceIDs: search.searchedSourceIDs,
            pendingSourceIDs: search.pendingSourceIDs,
            skippedSourceIDs: search.skippedSourceIDs
        )
    }

    /// Cache counters of the in-memory vector index (counts and bytes only).
    func vectorIndexStatistics() async -> EmbeddingVectorIndex.Statistics {
        await vectorIndex.statistics()
    }

    /// Returns once the in-memory vector index is not loading anything.
    func waitForVectorIndex() async {
        await vectorIndex.waitUntilIdle()
    }

    /// Change counters per source for one index identifier, kept by
    /// triggers on the `embeddings` table: `revision` moves on every insert,
    /// update and delete of a stored vector (including deletes cascaded from
    /// chunks and documents), `removals` on deletes, `rewrites` on updates in
    /// place. One tiny indexed read per search.
    func embeddingRevisions(indexIdentifier: String) throws -> [UUID: EmbeddingRevision] {
        try ensureMigrated()
        var revisions: [UUID: EmbeddingRevision] = [:]
        for row in try connection.rows(
            "SELECT source_id, revision, removals, rewrites FROM embedding_revisions WHERE index_identifier = ?",
            [.text(indexIdentifier)]
        ) {
            revisions[try row.uuid("source_id")] = EmbeddingRevision(
                revision: try row.integer("revision"),
                removals: try row.integer("removals"),
                rewrites: try row.integer("rewrites")
            )
        }
        return revisions
    }

    /// Row IDs of one source's vectors under one identifier in
    /// `(after, through]`, ascending. Answered from
    /// `embeddings_identifier_source_index` alone (an index entry ends in the
    /// row ID), without reading a vector.
    func embeddingRowIDs(
        sourceID: UUID,
        indexIdentifier: String,
        after start: Int64?,
        through end: Int64,
        limit: Int
    ) throws -> [Int64] {
        try ensureMigrated()
        var rowIDs: [Int64] = []
        rowIDs.reserveCapacity(limit)
        try connection.forEachRow(
            """
            SELECT id FROM embeddings
            WHERE index_identifier = ? AND source_id = ? AND id > ? AND id <= ?
            ORDER BY id
            LIMIT ?
            """,
            [
                .text(indexIdentifier), .text(sourceID.uuidString),
                .integer(Int(start ?? Int64.min)), .integer(Int(end)), .integer(limit)
            ]
        ) { statement in
            rowIDs.append(sqlite3_column_int64(statement, 0))
        }
        return rowIDs
    }

    /// Deletes up to `limit` vectors made by `embeddingModel`, under any
    /// identifier, and says how many of each source. Empty when none is left;
    /// the chunks the model could not embed then get another try too.
    func deleteEmbeddings(madeBy embeddingModel: String, limit: Int) throws -> [UUID: Int] {
        try ensureMigrated()
        let identifiers = try connection.rows("SELECT DISTINCT index_identifier FROM embedding_revisions")
            .map { try $0.text("index_identifier") }
            .filter { EmbeddingIndex.identifier($0, isFor: embeddingModel) }
        for identifier in identifiers {
            let rows = try connection.rows(
                "SELECT id, source_id FROM embeddings WHERE index_identifier = ? ORDER BY id LIMIT ?",
                [.text(identifier), .integer(max(1, limit))]
            )
            guard let last = rows.last else { continue }
            var deleted: [UUID: Int] = [:]
            for row in rows { deleted[try row.uuid("source_id"), default: 0] += 1 }
            try connection.execute(
                "DELETE FROM embeddings WHERE index_identifier = ? AND id <= ?",
                [.text(identifier), .integer(try last.integer("id"))]
            )
            return deleted
        }
        for identifier in identifiers {
            try connection.execute("DELETE FROM embedding_failures WHERE index_identifier = ?", [.text(identifier)])
        }
        return [:]
    }

    /// Answered from `embeddings_identifier_source_index` alone.
    func embeddingVectorCount(sourceID: UUID, indexIdentifier: String) throws -> Int {
        try ensureMigrated()
        return try connection.integer(
            "SELECT COUNT(*) FROM embeddings WHERE index_identifier = ? AND source_id = ?",
            [.text(indexIdentifier), .text(sourceID.uuidString)]
        )
    }

    func embeddingVectorPage(
        sourceID: UUID,
        indexIdentifier: String,
        dimension: Int,
        after cursor: Int64?,
        limit: Int
    ) throws -> EmbeddingVectorPage {
        try ensureMigrated()
        guard dimension > 0, limit > 0 else { return EmbeddingVectorPage() }
        let byteCount = dimension * EmbeddingVectorCodec.bytesPerComponent
        // This runs once per stored vector of a source, in a debug build too,
        // so each row is a few C calls and one copy straight from SQLite's
        // buffer into the page: no row dictionary, no `Data`, no `String`.
        // Rows are read in `id` order: the order they were inserted and lie
        // in the file, so a cold load is mostly sequential I/O, and vectors
        // added later always come after the cursor
        // (`embeddings_identifier_source_index` ends in the row ID like every
        // index, and serves this query directly).
        var chunkIDs: [UUID] = []
        chunkIDs.reserveCapacity(limit)
        var rowIDs: [Int64] = []
        rowIDs.reserveCapacity(limit)
        var rowCount = 0
        var lastRowID = cursor
        var vectors = try [Float](unsafeUninitializedCapacity: limit * dimension) { buffer, initializedCount in
            try connection.forEachRow(
                """
                SELECT id, chunk_id, vector FROM embeddings
                WHERE index_identifier = ? AND source_id = ? AND id > ?
                ORDER BY id
                LIMIT ?
                """,
                [
                    .text(indexIdentifier), .text(sourceID.uuidString),
                    .integer(Int(cursor ?? Int64.min)), .integer(limit)
                ]
            ) { statement in
                rowCount += 1
                lastRowID = sqlite3_column_int64(statement, 0)
                var id: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                // A vector of another dimension cannot be compared with the query.
                guard let text = sqlite3_column_text(statement, 1),
                      withUnsafeMutableBytes(of: &id, { bytes in
                          uuid_parse(
                              UnsafeRawPointer(text).assumingMemoryBound(to: CChar.self),
                              bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
                          )
                      }) == 0,
                      let blob = sqlite3_column_blob(statement, 2),
                      Int(sqlite3_column_bytes(statement, 2)) == byteCount else { return }
                EmbeddingVectorCodec.decode(
                    blob,
                    byteCount: byteCount,
                    into: buffer.baseAddress! + chunkIDs.count * dimension
                )
                chunkIDs.append(UUID(uuid: id))
                rowIDs.append(lastRowID ?? 0)
                initializedCount = chunkIDs.count * dimension
            }
        }
        if chunkIDs.count < limit {
            // Do not keep a full page of capacity for a partly filled one.
            let componentCount = chunkIDs.count * dimension
            vectors = componentCount == 0 ? [] : [Float](unsafeUninitializedCapacity: componentCount) { buffer, initializedCount in
                vectors.withUnsafeBufferPointer { filled in
                    buffer.baseAddress!.update(from: filled.baseAddress!, count: componentCount)
                }
                initializedCount = componentCount
            }
        }
        return EmbeddingVectorPage(chunkIDs: chunkIDs, rowIDs: rowIDs, vectors: vectors, cursor: lastRowID, hasMore: rowCount == limit)
    }

    private func liveChunks(ids: [UUID], sourceIDs: Set<UUID>?) throws -> [UUID: StoredChunk] {
        guard !ids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let rows = try connection.rows(
            """
            SELECT c.id, c.document_id, c.source_id, c.text, c.start_offset, c.end_offset, c.page_number, c.line_start, c.line_end
            FROM chunks c
            WHERE c.id IN (\(placeholders)) AND \(Self.liveChunkPredicate)
            """,
            ids.map { .text($0.uuidString) }
        )
        var chunks: [UUID: StoredChunk] = [:]
        for row in rows {
            let chunk = try StoredChunk(row: row)
            guard sourceIDs?.contains(chunk.sourceID) != false else { continue }
            chunks[chunk.id] = chunk
        }
        return chunks
    }

    /// Returns a small, secondary evidence set that shares an extracted entity with direct matches.
    /// Direct FTS/vector candidates remain primary; this becomes useful after graph extraction runs.
    func graphRelatedChunks(
        to chunkIDs: [UUID],
        limit: Int = 4,
        sourceIDs: Set<UUID>? = nil
    ) throws -> [StoredChunk] {
        try ensureMigrated()
        guard !chunkIDs.isEmpty, sourceIDs?.isEmpty != true else { return [] }
        let placeholders = Array(repeating: "?", count: chunkIDs.count).joined(separator: ",")
        let orderedSourceIDs = sourceIDs?.sorted { $0.uuidString < $1.uuidString } ?? []
        let sourceClause = orderedSourceIDs.isEmpty
            ? ""
            : " AND c.source_id IN (\(Array(repeating: "?", count: orderedSourceIDs.count).joined(separator: ",")))"
        let rows = try connection.rows(
            """
            SELECT DISTINCT c.id, c.document_id, c.source_id, c.text, c.start_offset, c.end_offset, c.page_number, c.line_start, c.line_end
            FROM mentions seed
            JOIN mentions related ON related.entity_id = seed.entity_id
            JOIN chunks c ON c.id = related.chunk_id
            JOIN documents d ON d.id = c.document_id
            WHERE seed.chunk_id IN (\(placeholders))
              AND c.is_deleted = 0 AND d.is_deleted = 0
              \(sourceClause)
            LIMIT ?
            """,
            chunkIDs.map { .text($0.uuidString) }
                + orderedSourceIDs.map { .text($0.uuidString) }
                + [.integer(limit)]
        )
        return try rows.map(StoredChunk.init(row:))
    }

    func remove(chunkID: UUID) throws {
        try ensureMigrated()
        try connection.transaction {
            try deleteGraphFacts(provenanceChunkID: chunkID.uuidString)
            try connection.execute("DELETE FROM embeddings WHERE chunk_id = ?", [.text(chunkID.uuidString)])
            try deleteFTSRow(chunkID: chunkID.uuidString)
            try connection.execute("DELETE FROM chunks WHERE id = ?", [.text(chunkID.uuidString)])
        }
    }

    func save(conversation: StoredConversation, messages: [StoredMessage]) throws {
        try ensureMigrated()
        try connection.transaction {
            try connection.execute(
                """
                INSERT INTO conversations(id, title, greeting, model_identifier, created_at, updated_at, is_archived, is_pinned)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET title = excluded.title, greeting = excluded.greeting, model_identifier = excluded.model_identifier, updated_at = excluded.updated_at, is_archived = excluded.is_archived, is_pinned = excluded.is_pinned
                """,
                [.text(conversation.id.uuidString), .text(conversation.title), .text(conversation.greeting), .text(conversation.modelIdentifier), .double(conversation.createdAt.timeIntervalSince1970), .double(conversation.updatedAt.timeIntervalSince1970), .integer(conversation.isArchived ? 1 : 0), .integer(conversation.isPinned ? 1 : 0)]
            )
            try connection.execute("DELETE FROM messages WHERE conversation_id = ?", [.text(conversation.id.uuidString)])
            for message in messages { try insert(message) }
        }
    }

    func conversation(id: UUID) throws -> StoredConversation? {
        try ensureMigrated()
        guard let row = try connection.row("SELECT id, title, greeting, model_identifier, created_at, updated_at, is_archived, is_pinned FROM conversations WHERE id = ?", [.text(id.uuidString)]) else { return nil }
        return try StoredConversation(row: row)
    }

    func conversations() throws -> [StoredConversation] {
        try ensureMigrated()
        return try connection.rows("SELECT id, title, greeting, model_identifier, created_at, updated_at, is_archived, is_pinned FROM conversations ORDER BY updated_at DESC").map(StoredConversation.init(row:))
    }

    func messages(conversationID: UUID) throws -> [StoredMessage] {
        try ensureMigrated()
        return try connection.rows(
            "SELECT id, conversation_id, role, text, created_at, grounding_source_ids, grounding_chunk_ids FROM messages WHERE conversation_id = ? ORDER BY created_at",
            [.text(conversationID.uuidString)]
        ).map(StoredMessage.init(row:))
    }

    func cachedResponse(for key: String) throws -> CachedResponse? {
        try ensureMigrated()
        guard let row = try connection.row(
            "SELECT response, cited_chunk_ids FROM response_cache WHERE cache_key = ?",
            [.text(key)]
        ) else { return nil }
        try connection.execute(
            "UPDATE response_cache SET accessed_at = ? WHERE cache_key = ?",
            [.double(Date.now.timeIntervalSince1970), .text(key)]
        )
        let chunkIDs = (try? JSONDecoder().decode([String].self, from: row.data("cited_chunk_ids"))) ?? []
        return CachedResponse(text: try row.text("response"), citedChunkIDs: chunkIDs.compactMap(UUID.init(uuidString:)))
    }

    func saveCachedResponse(_ response: CachedResponse, key: String, model: String, sourceRevision: String) throws {
        try ensureMigrated()
        let now = Date.now.timeIntervalSince1970
        let chunkIDs = try JSONEncoder().encode(response.citedChunkIDs.map(\.uuidString))
        try connection.execute(
            """
            INSERT INTO response_cache(cache_key, response, model, source_revision, created_at, accessed_at, cited_chunk_ids)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(cache_key) DO UPDATE SET response = excluded.response, model = excluded.model,
                source_revision = excluded.source_revision, accessed_at = excluded.accessed_at,
                cited_chunk_ids = excluded.cited_chunk_ids
            """,
            [.text(key), .text(response.text), .text(model), .text(sourceRevision), .double(now), .double(now), .blob(chunkIDs)]
        )
        try connection.execute(
            "DELETE FROM response_cache WHERE cache_key NOT IN (SELECT cache_key FROM response_cache ORDER BY accessed_at DESC LIMIT 500)"
        )
    }

    func removeCachedResponses() throws {
        try ensureMigrated()
        try connection.execute("DELETE FROM response_cache")
    }

    func storageUsage() throws -> StorageUsage {
        try ensureMigrated()
        let pageSize = Int64(try connection.integer("PRAGMA page_size"))
        return StorageUsage(
            totalBytes: Int64(try connection.integer("PRAGMA page_count")) * pageSize,
            unusedBytes: Int64(try connection.integer("PRAGMA freelist_count")) * pageSize,
            savedAnswerCount: try connection.integer("SELECT COUNT(*) FROM response_cache")
        )
    }

    /// Writes the database anew without the pages nothing uses. Questions and
    /// syncs wait meanwhile: about half a minute for 2 GB of content. SQLite
    /// keeps the old file until the new one is complete, so stopping halfway
    /// loses nothing. Every table whose row numbers are used elsewhere names
    /// them as its primary key, which keeps them unchanged.
    func releaseUnusedSpace() throws {
        let usage = try storageUsage()
        // Once for the temporary copy and once for the log it is written through.
        let needed = (usage.totalBytes - usage.unusedBytes) * 2
        let free = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? .max
        guard free > needed else { throw StorageError.notEnoughFreeSpace(needed) }
        try connection.execute("VACUUM")
        _ = try connection.rows("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    func replaceConversations(_ conversations: [(conversation: StoredConversation, messages: [StoredMessage])]) throws {
        try ensureMigrated()
        try connection.transaction {
            try connection.execute("DELETE FROM messages")
            try connection.execute("DELETE FROM conversations")
            for entry in conversations {
                try insert(entry.conversation)
                for message in entry.messages { try insert(message) }
            }
        }
    }

    func save(memory: StoredMemory) throws {
        try ensureMigrated()
        try connection.execute(
            """
            INSERT INTO memories(id, owner_id, text, created_at, updated_at) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET owner_id = excluded.owner_id, text = excluded.text, updated_at = excluded.updated_at
            """,
            [.text(memory.id.uuidString), .text(memory.ownerID), .text(memory.text), .double(memory.createdAt.timeIntervalSince1970), .double(memory.updatedAt.timeIntervalSince1970)]
        )
    }

    func memories(ownerID: String) throws -> [StoredMemory] {
        try ensureMigrated()
        return try connection.rows("SELECT id, owner_id, text, created_at, updated_at FROM memories WHERE owner_id = ? ORDER BY created_at", [.text(ownerID)]).map {
            StoredMemory(id: try $0.uuid("id"), ownerID: try $0.text("owner_id"), text: try $0.text("text"), createdAt: try $0.date("created_at"), updatedAt: try $0.date("updated_at"))
        }
    }

    func remove(memoryID: UUID) throws {
        try ensureMigrated()
        try connection.execute("DELETE FROM memories WHERE id = ?", [.text(memoryID.uuidString)])
    }

    func removeAllMemories(ownerID: String) throws {
        try ensureMigrated()
        try connection.execute("DELETE FROM memories WHERE owner_id = ?", [.text(ownerID)])
    }

    func replaceGraph(for sourceID: UUID, entities: [StoredEntity], aliases: [String: UUID], mentions: [StoredMention], relationships: [StoredRelationship]) throws {
        try ensureMigrated()
        try connection.transaction {
            let entityIDs = try connection.rows("SELECT id FROM entities WHERE source_id = ?", [.text(sourceID.uuidString)]).compactMap { try? $0.text("id") }
            for entityID in entityIDs { try connection.execute("DELETE FROM entities WHERE id = ?", [.text(entityID)]) }
            for entity in entities {
                try connection.execute("INSERT INTO entities(id, source_id, type, name, created_at) VALUES (?, ?, ?, ?, ?)", [.text(entity.id.uuidString), .text(sourceID.uuidString), .text(entity.type), .text(entity.name), .double(entity.createdAt.timeIntervalSince1970)])
            }
            for (alias, entityID) in aliases { try connection.execute("INSERT INTO entity_aliases(entity_id, alias) VALUES (?, ?)", [.text(entityID.uuidString), .text(alias)]) }
            for mention in mentions { try connection.execute("INSERT INTO mentions(id, entity_id, chunk_id, start_offset, end_offset, confidence) VALUES (?, ?, ?, ?, ?, ?)", [.text(mention.id.uuidString), .text(mention.entityID.uuidString), .text(mention.chunkID.uuidString), .integer(mention.startOffset), .integer(mention.endOffset), .double(mention.confidence)]) }
            for relationship in relationships { try connection.execute("INSERT INTO relationships(id, from_entity_id, to_entity_id, type, provenance_chunk_id, confidence) VALUES (?, ?, ?, ?, ?, ?)", [.text(relationship.id.uuidString), .text(relationship.fromEntityID.uuidString), .text(relationship.toEntityID.uuidString), .text(relationship.type), relationship.provenanceChunkID.map { .text($0.uuidString) } ?? .null, .double(relationship.confidence)]) }
        }
    }

    /// Stores independently inspectable, source-backed graph facts. Aliases below the
    /// high-confidence threshold remain recorded but are never used for automatic lookup.
    func save(graph mutation: GraphMutation) throws {
        try ensureMigrated()
        try connection.transaction {
            try insertGraph(mutation)
        }
    }

    /// Saves one page of a graph-extraction job and the job's progress in one
    /// transaction, so a crash never leaves a page saved but not counted.
    func save(graph mutation: GraphMutation, recordingProgressOf job: IndexingJob) throws {
        try ensureMigrated()
        try connection.transaction {
            try insertGraph(mutation)
            try saveProgress(of: job)
        }
    }

    /// A chunk a re-sync removed after its page was read is skipped, not
    /// failed on its foreign key: its facts went with it.
    private func insertGraph(_ mutation: GraphMutation) throws {
        for entity in mutation.entities {
            try connection.execute("INSERT INTO entities(id, source_id, type, name, created_at, confidence) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name, confidence = excluded.confidence", [.text(entity.id.uuidString), .text(entity.sourceID.uuidString), .text(entity.type.rawValue), .text(entity.name), .double(Date.now.timeIntervalSince1970), .double(entity.confidence)])
        }
        for alias in mutation.aliases { try connection.execute("INSERT INTO entity_aliases(entity_id, alias, confidence) VALUES (?, ?, ?) ON CONFLICT(entity_id, alias) DO UPDATE SET confidence = excluded.confidence", [.text(alias.entityID.uuidString), .text(alias.value), .double(alias.confidence)]) }
        for mention in mutation.mentions { try connection.execute("INSERT INTO mentions(id, entity_id, chunk_id, start_offset, end_offset, confidence) SELECT ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM chunks WHERE id = ?3) ON CONFLICT(id) DO UPDATE SET confidence = excluded.confidence", [.text(mention.id.uuidString), .text(mention.entityID.uuidString), .text(mention.provenanceChunkID.uuidString), .integer(mention.startOffset), .integer(mention.endOffset), .double(mention.confidence)]) }
        for relationship in mutation.relationships { try connection.execute("INSERT INTO relationships(id, from_entity_id, to_entity_id, type, provenance_chunk_id, confidence) SELECT ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM chunks WHERE id = ?5) ON CONFLICT(id) DO UPDATE SET confidence = excluded.confidence", [.text(relationship.id.uuidString), .text(relationship.fromEntityID.uuidString), .text(relationship.toEntityID.uuidString), .text(relationship.type.rawValue), .text(relationship.provenanceChunkID.uuidString), .double(relationship.confidence)]) }
    }

    func entity(matching name: String) throws -> GraphEntity? {
        try ensureMigrated()
        guard let row = try connection.row("SELECT id, source_id, type, name, confidence FROM entities WHERE lower(name) = lower(?) UNION SELECT e.id, e.source_id, e.type, e.name, e.confidence FROM entities e JOIN entity_aliases a ON a.entity_id = e.id WHERE lower(a.alias) = lower(?) AND a.confidence >= 0.8 LIMIT 1", [.text(name), .text(name)]) else { return nil }
        return try graphEntity(row)
    }

    func expandGraph(fromChunkIDs chunkIDs: [UUID], maximumDepth: Int = 1, maximumResults: Int = 8) throws -> [GraphEvidence] {
        try ensureMigrated()
        guard !chunkIDs.isEmpty, maximumDepth > 0, maximumResults > 0 else { return [] }
        var frontier = Set(chunkIDs.map(\.uuidString)); var visited = Set<String>(); var evidence: [GraphEvidence] = []
        for _ in 0..<maximumDepth where evidence.count < maximumResults {
            let entityIDs = try frontier.flatMap { id in try connection.rows("SELECT entity_id FROM mentions WHERE chunk_id = ?", [.text(id)]).map { try $0.text("entity_id") } }
            guard !entityIDs.isEmpty else { break }
            frontier.removeAll()
            for entityID in entityIDs where visited.insert(entityID).inserted {
                for row in try connection.rows("SELECT r.id, r.from_entity_id, r.to_entity_id, r.type, r.provenance_chunk_id, r.confidence, f.source_id AS from_source_id, f.type AS from_type, f.name AS from_name, f.confidence AS from_confidence, t.source_id AS to_source_id, t.type AS to_type, t.name AS to_name, t.confidence AS to_confidence FROM relationships r JOIN entities f ON f.id = r.from_entity_id JOIN entities t ON t.id = r.to_entity_id WHERE r.from_entity_id = ? OR r.to_entity_id = ? ORDER BY r.confidence DESC LIMIT ?", [.text(entityID), .text(entityID), .integer(maximumResults - evidence.count)]) {
                    let relation = GraphRelationship(id: try row.uuid("id"), fromEntityID: try row.uuid("from_entity_id"), toEntityID: try row.uuid("to_entity_id"), type: GraphRelationshipType(rawValue: try row.text("type")) ?? .relatedTo, provenanceChunkID: try row.uuid("provenance_chunk_id"), confidence: try row.double("confidence"))
                    let from = GraphEntity(id: relation.fromEntityID, sourceID: try row.uuid("from_source_id"), type: GraphEntityType(rawValue: try row.text("from_type")) ?? .topic, name: try row.text("from_name"), confidence: try row.double("from_confidence"))
                    let to = GraphEntity(id: relation.toEntityID, sourceID: try row.uuid("to_source_id"), type: GraphEntityType(rawValue: try row.text("to_type")) ?? .topic, name: try row.text("to_name"), confidence: try row.double("to_confidence"))
                    evidence.append(GraphEvidence(relationship: relation, from: from, to: to)); frontier.insert(relation.provenanceChunkID.uuidString)
                    if evidence.count == maximumResults { break }
                }
            }
        }
        return evidence
    }

    func graphEvidence(matching query: String, maximumResults: Int = 4) throws -> [GraphEvidence] {
        try ensureMigrated()
        let tokens = query.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 1 }
        guard !tokens.isEmpty else { return [] }
        let entities = try tokens.compactMap { try entity(matching: $0) }
        guard !entities.isEmpty else { return [] }
        let seedChunkIDs = try entities.flatMap { entity in try connection.rows("SELECT chunk_id FROM mentions WHERE entity_id = ?", [.text(entity.id.uuidString)]).map { try $0.uuid("chunk_id") } }
        return try expandGraph(fromChunkIDs: seedChunkIDs, maximumDepth: 1, maximumResults: maximumResults)
    }

    func save(job: IndexingJob) throws {
        try ensureMigrated()
        try connection.execute(
            "INSERT INTO indexing_jobs(id, source_id, state, detail, created_at, updated_at, kind, chunk_ids, attempts, processed_chunk_count) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET state = excluded.state, detail = excluded.detail, kind = excluded.kind, chunk_ids = excluded.chunk_ids, attempts = excluded.attempts, updated_at = excluded.updated_at, processed_chunk_count = excluded.processed_chunk_count",
            [
                .text(job.id.uuidString), .text(job.sourceID.uuidString), .text(job.state.rawValue),
                job.detail.map(SQLiteValue.text) ?? .null, .double(job.createdAt.timeIntervalSince1970),
                .double(job.updatedAt.timeIntervalSince1970), .text(job.kind.rawValue),
                .blob(try JSONEncoder().encode(job.chunkIDs)), .integer(job.attempts),
                .integer(job.processedChunkCount)
            ]
        )
    }

    func indexingJobs(sourceID: UUID) throws -> [IndexingJob] {
        try ensureMigrated()
        return try connection.rows(
            "SELECT id, source_id, state, detail, created_at, updated_at, kind, chunk_ids, attempts, processed_chunk_count FROM indexing_jobs WHERE source_id = ? ORDER BY created_at",
            [.text(sourceID.uuidString)]
        ).map(IndexingJob.init(row:))
    }

    /// Open jobs, least recently touched first. A job that failed is re-opened
    /// with a fresh `updated_at` (and has attempts behind it), so a source that
    /// keeps failing runs after every source that has not been tried yet.
    func pendingIndexingJobs() throws -> [IndexingJob] {
        try ensureMigrated()
        return try connection.rows(
            "SELECT id, source_id, state, detail, created_at, updated_at, kind, chunk_ids, attempts, processed_chunk_count FROM indexing_jobs WHERE state IN ('pending', 'processing') ORDER BY updated_at, attempts, created_at",
            []
        ).map(IndexingJob.init(row:))
    }

    /// Open jobs other than `jobID`, not counting the embedding jobs of
    /// `sourceIDs`. A long embedding job asks this to decide whether to step
    /// aside; it reads no chunk lists.
    func openIndexingJobCount(excluding jobID: UUID, ignoringEmbeddingJobsOf sourceIDs: Set<UUID>) throws -> Int {
        try ensureMigrated()
        let orderedSourceIDs = sourceIDs.sorted { $0.uuidString < $1.uuidString }
        let ignoredSources = orderedSourceIDs.isEmpty
            ? ""
            : " AND NOT (kind = 'embedding' AND source_id IN (\(Array(repeating: "?", count: orderedSourceIDs.count).joined(separator: ","))))"
        return try connection.integer(
            "SELECT COUNT(*) FROM indexing_jobs WHERE state IN ('pending', 'processing') AND id != ?\(ignoredSources)",
            [.text(jobID.uuidString)] + orderedSourceIDs.map { .text($0.uuidString) }
        )
    }

    /// Updates a job's mutable progress fields without re-encoding its chunk
    /// list, so a long embedding job can checkpoint after every batch.
    func saveProgress(of job: IndexingJob) throws {
        try ensureMigrated()
        try connection.execute(
            "UPDATE indexing_jobs SET state = ?, detail = ?, attempts = ?, updated_at = ?, processed_chunk_count = ? WHERE id = ?",
            [
                .text(job.state.rawValue), job.detail.map(SQLiteValue.text) ?? .null,
                .integer(job.attempts), .double(job.updatedAt.timeIntervalSince1970),
                .integer(job.processedChunkCount), .text(job.id.uuidString)
            ]
        )
    }

    /// The sources among `sourceIDs` that meaning-based search cannot see in
    /// full yet: a live chunk has no vector for `indexIdentifier`, and the
    /// source is still being embedded (an open embedding job, or no vector
    /// at all yet). Chunks the model could not embed (set aside in
    /// `embedding_failures`) are not a gap, and neither is a source whose
    /// last pass finished with chunks still missing: neither is "not indexed
    /// yet". One existence probe per source, so it stops at the first gap.
    func sourceIDsMissingVectors(indexIdentifier: String, sourceIDs: Set<UUID>) throws -> Set<UUID> {
        try ensureMigrated()
        var missing = Set<UUID>()
        for sourceID in sourceIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            let source = SQLiteValue.text(sourceID.uuidString)
            let gaps = try connection.rows(
                """
                SELECT 1 AS gap FROM chunks c
                LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = ?
                WHERE c.source_id = ? AND e.chunk_id IS NULL AND \(Self.liveChunkPredicate)
                  AND NOT EXISTS (SELECT 1 FROM embedding_failures f WHERE f.chunk_id = c.id AND f.index_identifier = ?)
                LIMIT 1
                """,
                [.text(indexIdentifier), source, .text(indexIdentifier)]
            )
            guard !gaps.isEmpty else { continue }
            let open = try connection.integer(
                "SELECT COUNT(*) FROM indexing_jobs WHERE source_id = ? AND kind = 'embedding' AND state IN ('pending', 'processing')",
                [source]
            )
            let embedded = try connection.rows(
                """
                SELECT 1 AS any_vector FROM embeddings e JOIN chunks c ON c.id = e.chunk_id
                WHERE c.source_id = ? AND e.index_identifier = ? LIMIT 1
                """,
                [source, .text(indexIdentifier)]
            )
            if open > 0 || embedded.isEmpty { missing.insert(sourceID) }
        }
        return missing
    }

    /// Live chunks and how many of them have a vector for `indexIdentifier`,
    /// per source. A vector stored under any other identifier is stale and
    /// counts as missing. Runs entirely on covering indexes (migration 14).
    func embeddingCoverage(indexIdentifier: String) throws -> [UUID: EmbeddingCoverage] {
        try ensureMigrated()
        embeddingCoverageQueryCount += 1
        let rows = try connection.rows(
            """
            SELECT c.source_id AS source_id, COUNT(*) AS live_count, COUNT(e.chunk_id) AS embedded_count
            FROM chunks c
            LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = ?
            WHERE \(Self.liveChunkPredicate)
            GROUP BY c.source_id
            """,
            [.text(indexIdentifier)]
        )
        let skipped = try setAsideChunkCounts(indexIdentifier: indexIdentifier, stillSetAsideAt: nil)
        let budgeted = try budgetedEmbeddingCounts(indexIdentifier: indexIdentifier)
        return Dictionary(uniqueKeysWithValues: try rows.map { row in
            let sourceID = try row.uuid("source_id")
            var coverage = EmbeddingCoverage(
                embeddedChunkCount: try row.integer("embedded_count"),
                liveChunkCount: try row.integer("live_count"),
                skippedChunkCount: skipped[sourceID] ?? 0
            )
            if let budget = budgeted[sourceID] {
                coverage.embeddedChunkCount = budget.embedded
                coverage.budgetedChunkCount = budget.budgeted
            }
            return (sourceID, coverage)
        })
    }

    /// For each ranked source that the shared budget does not cover in full:
    /// its live chunks within the budget, and how many of those have
    /// a vector for `indexIdentifier`. Sources within their budget are not
    /// listed; every one of their chunks is meant to be embedded.
    private func budgetedEmbeddingCounts(indexIdentifier: String) throws -> [UUID: (budgeted: Int, embedded: Int)] {
        let limited = try connection.rows(
            "SELECT source_id FROM embedding_budgets WHERE budgeted_chunk_count < live_chunk_count",
            []
        )
        var counts: [UUID: (budgeted: Int, embedded: Int)] = [:]
        for row in limited {
            let sourceID = try row.text("source_id")
            guard let counted = try connection.row(
                """
                SELECT COUNT(*) AS budgeted_count, COUNT(e.chunk_id) AS embedded_count
                FROM embedding_priority p
                JOIN chunks c ON c.document_id = p.document_id
                LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = ?
                WHERE p.source_id = ? AND p.within_budget = 1 AND \(Self.liveChunkPredicate)
                """,
                [.text(indexIdentifier), .text(sourceID)]
            ), let id = UUID(uuidString: sourceID) else { continue }
            counts[id] = (try counted.integer("budgeted_count"), try counted.integer("embedded_count"))
        }
        return counts
    }

    /// The embedding backfill. Every source that has live chunks without a
    /// vector for `indexIdentifier` (never embedded, lost when a re-sync
    /// replaced the chunk, or embedded under a stale identifier) and has no
    /// open embedding job gets one: its failed embedding jobs are re-opened,
    /// or a new job is created. Returns the missing-chunk count of each source
    /// that was queued. Costs one grouped anti-join when nothing is missing.
    ///
    /// Chunks the model could not embed (`recordEmbeddingFailure`) do not count
    /// as missing until their retry time, so a source whose only gap is such a
    /// chunk is not queued on every pass. A re-opened job gets a fresh
    /// `updated_at`, which puts it behind the jobs that have not been tried.
    func queueEmbeddingBackfill(
        indexIdentifier: String,
        excludingSourceIDs: Set<UUID> = [],
        now: Date = .now
    ) throws -> [UUID: Int] {
        try ensureMigrated()
        let backlog = try connection.rows(
            """
            SELECT c.source_id AS source_id, COUNT(*) - COUNT(e.chunk_id) AS missing_count
            FROM chunks c
            LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = ?
            WHERE \(Self.liveChunkPredicate)
            GROUP BY c.source_id
            HAVING COUNT(e.chunk_id) < COUNT(*)
            """,
            [.text(indexIdentifier)]
        )
        guard !backlog.isEmpty else { return [:] }
        // Markers written for another identifier describe vectors nobody asks
        // for any more; a new identifier starts every chunk with a clean slate.
        try connection.execute(
            "DELETE FROM embedding_failures WHERE index_identifier != ?",
            [.text(indexIdentifier)]
        )
        let setAside = try setAsideChunkCounts(indexIdentifier: indexIdentifier, stillSetAsideAt: now)
        // A source over its embedding budget is missing only what its budget
        // still lacks; the chunks beyond it are never embedded, so counting
        // them would queue the source on every pass.
        let budgeted = try budgetedEmbeddingCounts(indexIdentifier: indexIdentifier)

        var queued: [UUID: Int] = [:]
        try connection.transaction {
            for row in backlog {
                let sourceID = try row.uuid("source_id")
                let rawMissingCount: Int
                if let budget = budgeted[sourceID] {
                    rawMissingCount = budget.budgeted - budget.embedded
                } else {
                    rawMissingCount = try row.integer("missing_count")
                }
                let missingCount = rawMissingCount - (setAside[sourceID] ?? 0)
                guard missingCount > 0, !excludingSourceIDs.contains(sourceID) else { continue }
                let sourceBinding: [SQLiteValue] = [.text(sourceID.uuidString)]
                let openJobCount = try connection.integer(
                    "SELECT COUNT(*) FROM indexing_jobs WHERE source_id = ? AND kind = 'embedding' AND state IN ('pending', 'processing')",
                    sourceBinding
                )
                guard openJobCount == 0 else { continue }

                let detail = "Queued by backfill: \(missingCount) chunks have no current embedding."
                let failedJobCount = try connection.integer(
                    "SELECT COUNT(*) FROM indexing_jobs WHERE source_id = ? AND kind = 'embedding' AND state = 'failed'",
                    sourceBinding
                )
                if failedJobCount > 0 {
                    try connection.execute(
                        "UPDATE indexing_jobs SET state = 'pending', detail = ?, updated_at = ? WHERE source_id = ? AND kind = 'embedding' AND state = 'failed'",
                        [.text(detail), .double(now.timeIntervalSince1970), .text(sourceID.uuidString)]
                    )
                } else {
                    try save(job: IndexingJob(
                        sourceID: sourceID,
                        kind: .embedding,
                        detail: detail,
                        createdAt: now,
                        updatedAt: now
                    ))
                }
                queued[sourceID] = missingCount
            }
        }
        return queued
    }

    /// The next live chunks of a source that have no vector for
    /// `indexIdentifier`, in chunk-ID order after `afterChunkID`. Embedding
    /// work pages through this so only one batch of text is in memory. Chunks
    /// set aside by `recordEmbeddingFailure` are left out until their retry time.
    ///
    /// A ranked source (`refreshEmbeddingBudgets`) is read in its embedding
    /// order instead, `afterPosition` and `afterChunkID` naming the last item
    /// of the previous batch, and only from documents within its budget.
    /// Documents committed since the ranking are left for the next ranking.
    func chunksMissingEmbedding(
        sourceID: UUID,
        indexIdentifier: String,
        afterChunkID: UUID? = nil,
        afterPosition: EmbeddingPriorityPosition? = nil,
        limit: Int,
        now: Date = .now
    ) throws -> [EmbeddingWorkItem] {
        try ensureMigrated()
        guard limit > 0 else { return [] }
        let isRanked = try connection.row(
            "SELECT 1 AS ranked FROM embedding_budgets WHERE source_id = ?",
            [.text(sourceID.uuidString)]
        ) != nil
        let rows: [SQLiteRow]
        if isRanked {
            // The index on (source, within budget, priority, external ID)
            // gives the order; only each document's few chunks are sorted, by
            // their place in the document.
            rows = try connection.rows(
                """
                SELECT c.id AS id, c.text AS text, c.document_id AS document_id, c.start_offset AS start_offset,
                       p.priority AS priority, p.external_id AS external_id
                FROM embedding_priority p
                JOIN chunks c ON c.document_id = p.document_id
                LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = ?1
                WHERE p.source_id = ?2 AND p.within_budget = 1
                  AND (p.priority, p.external_id) >= (?3, ?4)
                  AND NOT (p.priority = ?3 AND p.external_id = ?4 AND (c.start_offset, c.id) <= (?5, ?6))
                  AND \(Self.liveChunkPredicate)
                  AND e.chunk_id IS NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM embedding_failures f
                      WHERE f.chunk_id = c.id AND f.index_identifier = ?1 AND f.next_eligible_at > ?7
                  )
                ORDER BY p.priority, p.external_id, c.start_offset, c.id
                LIMIT ?8
                """,
                [
                    .text(indexIdentifier), .text(sourceID.uuidString),
                    .integer(afterPosition?.priority ?? -1), .text(afterPosition?.externalID ?? ""),
                    .integer(afterPosition?.startOffset ?? -1), .text(afterChunkID?.uuidString ?? ""),
                    .double(now.timeIntervalSince1970), .integer(limit)
                ]
            )
        } else {
            rows = try connection.rows(
                """
                SELECT c.id AS id, c.text AS text, c.document_id AS document_id
                FROM chunks c
                LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = ?
                WHERE c.source_id = ? AND c.id > ? AND \(Self.liveChunkPredicate)
                  AND e.chunk_id IS NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM embedding_failures f
                      WHERE f.chunk_id = c.id AND f.index_identifier = ? AND f.next_eligible_at > ?
                  )
                ORDER BY c.id
                LIMIT ?
                """,
                [
                    .text(indexIdentifier), .text(sourceID.uuidString),
                    .text(afterChunkID?.uuidString ?? ""),
                    .text(indexIdentifier), .double(now.timeIntervalSince1970), .integer(limit)
                ]
            )
        }
        guard !rows.isEmpty else { return [] }

        // What the embedded header is built from. Read once per document of
        // the batch, not joined per chunk: the dates sit behind the document
        // text, and SQLite walks that text to reach them.
        let sourceKind = try connection.row(
            "SELECT kind FROM sources WHERE id = ?",
            [.text(sourceID.uuidString)]
        ).map { try $0.text("kind") } ?? ""
        let documentIDs = Array(Set(try rows.map { try $0.text("document_id") }))
        var headers: [String: (title: String, date: Date?)] = [:]
        for row in try connection.rows(
            "SELECT id, title, created_at, modified_at FROM documents WHERE id IN (\(Array(repeating: "?", count: documentIDs.count).joined(separator: ",")))",
            documentIDs.map(SQLiteValue.text)
        ) {
            headers[try row.text("id")] = (
                try row.text("title"),
                row.optionalDate("modified_at") ?? row.optionalDate("created_at")
            )
        }
        return try rows.map { row in
            let documentID = try row.text("document_id")
            let header = headers[documentID]
            return EmbeddingWorkItem(
                chunkID: try row.uuid("id"),
                text: try row.text("text"),
                title: header?.title ?? "",
                date: header?.date,
                sourceKind: sourceKind,
                priorityPosition: isRanked
                    ? EmbeddingPriorityPosition(
                        priority: try row.integer("priority"),
                        externalID: try row.text("external_id"),
                        startOffset: try row.integer("start_offset")
                    )
                    : nil
            )
        }
    }

    /// Whether a source has been ranked for embedding (`refreshEmbeddingBudgets`).
    func hasEmbeddingBudget(sourceID: UUID) throws -> Bool {
        try ensureMigrated()
        return try connection.row(
            "SELECT 1 AS ranked FROM embedding_budgets WHERE source_id = ?",
            [.text(sourceID.uuidString)]
        ) != nil
    }

    /// Ranks the documents of every source of a budgeted kind
    /// (`EmbeddingBudget.budgetedKinds`) in one order across those sources,
    /// and marks the leading ones whose chunks fit in `chunkLimit` in all. The
    /// limit is shared, so several large folders together stay within what the
    /// in-memory vector index holds. The vectors and failure markers of
    /// documents that no longer fit are removed.
    ///
    /// Nothing is ranked again unless a source's verified content, its live
    /// document or chunk count, its ranked documents (a replaced document
    /// loses its row) or the limit changed; then all budgeted sources are
    /// ranked again, since one source's change moves the shared cut.
    @discardableResult
    func refreshEmbeddingBudgets(chunkLimit: Int, now: Date = .now) throws -> [UUID: EmbeddingBudgetSummary] {
        try ensureMigrated()
        let limit = max(1, chunkLimit)
        let kinds = EmbeddingBudget.budgetedKinds.map(\.rawValue).sorted()
        let sources = try connection.rows(
            """
            SELECT s.id AS id, COALESCE(h.content_revision, '') AS content_revision
            FROM sources s LEFT JOIN source_index_state h ON h.source_id = s.id
            WHERE s.kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))
            ORDER BY s.id
            """,
            kinds.map(SQLiteValue.text)
        )
        // One line per source of what the ranking depends on; all from indexes.
        var signatureLines = ["limit \(limit)"]
        for row in sources {
            let sourceID = try row.text("id")
            let binding: [SQLiteValue] = [.text(sourceID)]
            let liveDocuments = try connection.integer(
                "SELECT COUNT(*) FROM documents WHERE source_id = ? AND is_deleted = 0", binding
            )
            let liveChunks = try connection.integer(
                "SELECT COUNT(*) FROM chunks c WHERE c.source_id = ? AND \(Self.liveChunkPredicate)", binding
            )
            let rankedDocuments = try connection.integer(
                "SELECT COUNT(*) FROM embedding_priority p JOIN documents d ON d.id = p.document_id WHERE p.source_id = ? AND d.is_deleted = 0",
                binding
            )
            let hasBudget = try connection.row("SELECT 1 AS ranked FROM embedding_budgets WHERE source_id = ?", binding) != nil
            guard rankedDocuments == liveDocuments, hasBudget else {
                return try rankForEmbedding(sourceRows: sources, chunkLimit: limit, now: now)
            }
            signatureLines.append("\(sourceID)|\(try row.text("content_revision"))|\(liveDocuments)|\(liveChunks)")
        }
        let signature = signatureLines.joined(separator: "\n")
        guard (try metadata(Self.embeddingBudgetSignatureKey)) == signature else {
            return try rankForEmbedding(sourceRows: sources, chunkLimit: limit, now: now)
        }
        var summaries: [UUID: EmbeddingBudgetSummary] = [:]
        for row in try connection.rows("SELECT source_id, chunk_limit, live_chunk_count, budgeted_chunk_count FROM embedding_budgets", []) {
            guard let id = UUID(uuidString: try row.text("source_id")) else { continue }
            summaries[id] = EmbeddingBudgetSummary(
                chunkLimit: try row.integer("chunk_limit"),
                liveChunkCount: try row.integer("live_chunk_count"),
                budgetedChunkCount: try row.integer("budgeted_chunk_count")
            )
        }
        return summaries
    }

    private static let embeddingBudgetSignatureKey = "embedding_budget_signature"

    private func rankForEmbedding(sourceRows: [SQLiteRow], chunkLimit: Int, now: Date) throws -> [UUID: EmbeddingBudgetSummary] {
        let startedAt = Date.now
        struct Ranked {
            let sourceID: String
            let documentID: String
            let externalID: String
            let priority: Int
            let chunkCount: Int
        }
        var documents: [Ranked] = []
        var revisions: [String: String] = [:]
        var signatureCounts: [String: (documents: Int, chunks: Int)] = [:]
        for row in sourceRows {
            let sourceID = try row.text("id")
            revisions[sourceID] = try row.text("content_revision")
            let binding: [SQLiteValue] = [.text(sourceID)]
            // The tier is judged from the path inside the folder, so a folder
            // that itself sits under `docs/` does not rank everything first.
            let root = try sourceRootPath(sourceID: sourceID)
            var chunkCounts: [String: Int] = [:]
            for chunkRow in try connection.rows(
                "SELECT c.document_id AS document_id, COUNT(*) AS chunk_count FROM chunks c WHERE c.source_id = ? AND \(Self.liveChunkPredicate) GROUP BY c.document_id",
                binding
            ) {
                chunkCounts[try chunkRow.text("document_id")] = try chunkRow.integer("chunk_count")
            }
            // Answered from `documents_embedding_priority_index`, without the text.
            let rows = try connection.rows(
                "SELECT id, external_id, modified_at FROM documents WHERE source_id = ? AND is_deleted = 0",
                binding
            )
            for documentRow in rows {
                let documentID = try documentRow.text("id")
                let externalID = try documentRow.text("external_id")
                documents.append(Ranked(
                    sourceID: sourceID,
                    documentID: documentID,
                    externalID: externalID,
                    priority: EmbeddingPriority.key(
                        relativePath: EmbeddingPriority.relativePath(externalID: externalID, rootPath: root),
                        modifiedAt: documentRow.optionalDate("modified_at")
                    ),
                    chunkCount: chunkCounts[documentID] ?? 0
                ))
            }
            signatureCounts[sourceID] = (rows.count, chunkCounts.values.reduce(0, +))
        }
        // Ties are broken by path, then source, so the order is stable.
        documents.sort {
            ($0.priority, $0.externalID, $0.sourceID) < ($1.priority, $1.externalID, $1.sourceID)
        }

        // The leading documents, in order, while their chunks fit. The first
        // that does not fit ends the budget, so it is a prefix of the order.
        var ranking: [String: (sourceID: String, externalID: String, priority: Int, withinBudget: Bool)] = [:]
        ranking.reserveCapacity(documents.count)
        var budgetedCount = 0
        var budgetIsFull = false
        var perSource: [String: (live: Int, budgeted: Int)] = [:]
        for row in sourceRows { perSource[try row.text("id")] = (0, 0) }
        for document in documents {
            var counts = perSource[document.sourceID] ?? (0, 0)
            counts.live += document.chunkCount
            if !budgetIsFull, budgetedCount + document.chunkCount <= chunkLimit {
                budgetedCount += document.chunkCount
                counts.budgeted += document.chunkCount
                ranking[document.documentID] = (document.sourceID, document.externalID, document.priority, true)
            } else {
                budgetIsFull = true
                ranking[document.documentID] = (document.sourceID, document.externalID, document.priority, false)
            }
            perSource[document.sourceID] = counts
        }

        var existing: [String: (priority: Int, externalID: String, withinBudget: Bool)] = [:]
        for row in try connection.rows("SELECT document_id, priority, external_id, within_budget FROM embedding_priority", []) {
            existing[try row.text("document_id")] = (
                try row.integer("priority"), try row.text("external_id"), try row.integer("within_budget") != 0
            )
        }

        var removedVectorCount = 0
        try connection.transaction {
            try connection.withPreparedStatement("DELETE FROM embedding_priority WHERE document_id = ?") { delete in
                for documentID in existing.keys where ranking[documentID] == nil {
                    try delete([.text(documentID)])
                }
            }
            try connection.withPreparedStatement(
                """
                INSERT INTO embedding_priority(document_id, source_id, priority, external_id, within_budget) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(document_id) DO UPDATE SET priority = excluded.priority, external_id = excluded.external_id,
                    within_budget = excluded.within_budget
                """
            ) { upsert in
                for (documentID, rank) in ranking {
                    if let current = existing[documentID], current.priority == rank.priority,
                       current.externalID == rank.externalID, current.withinBudget == rank.withinBudget {
                        continue
                    }
                    try upsert([
                        .text(documentID), .text(rank.sourceID), .integer(rank.priority),
                        .text(rank.externalID), .integer(rank.withinBudget ? 1 : 0)
                    ])
                }
            }
            // Vectors of documents that left the budget (or never were in
            // it: the first ranking of a source embedded without one).
            for (documentID, rank) in ranking where !rank.withinBudget && existing[documentID]?.withinBudget != false {
                let documentBinding: [SQLiteValue] = [.text(documentID)]
                try connection.execute(
                    "DELETE FROM embedding_failures WHERE chunk_id IN (SELECT id FROM chunks WHERE document_id = ?)",
                    documentBinding
                )
                removedVectorCount += try connection.integer(
                    "SELECT COUNT(*) FROM embeddings WHERE chunk_id IN (SELECT id FROM chunks WHERE document_id = ?)",
                    documentBinding
                )
                try connection.execute(
                    "DELETE FROM embeddings WHERE chunk_id IN (SELECT id FROM chunks WHERE document_id = ?)",
                    documentBinding
                )
            }
            try connection.execute(
                "DELETE FROM embedding_budgets WHERE source_id NOT IN (SELECT id FROM sources WHERE kind IN (\(Array(repeating: "?", count: EmbeddingBudget.budgetedKinds.count).joined(separator: ","))))",
                EmbeddingBudget.budgetedKinds.map(\.rawValue).sorted().map(SQLiteValue.text)
            )
            try connection.withPreparedStatement(
                """
                INSERT INTO embedding_budgets(source_id, content_revision, chunk_limit, live_chunk_count, budgeted_chunk_count, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(source_id) DO UPDATE SET content_revision = excluded.content_revision,
                    chunk_limit = excluded.chunk_limit, live_chunk_count = excluded.live_chunk_count,
                    budgeted_chunk_count = excluded.budgeted_chunk_count, updated_at = excluded.updated_at
                """
            ) { upsert in
                for (sourceID, counts) in perSource {
                    try upsert([
                        .text(sourceID), .text(revisions[sourceID] ?? ""), .integer(chunkLimit),
                        .integer(counts.live), .integer(counts.budgeted), .double(now.timeIntervalSince1970)
                    ])
                }
            }
            var signatureLines = ["limit \(chunkLimit)"]
            for sourceID in perSource.keys.sorted() {
                let counts = signatureCounts[sourceID] ?? (0, 0)
                signatureLines.append("\(sourceID)|\(revisions[sourceID] ?? "")|\(counts.documents)|\(counts.chunks)")
            }
            try setMetadata(Self.embeddingBudgetSignatureKey, value: signatureLines.joined(separator: "\n"))
        }
        // Counts only.
        logger.notice(
            "Embedding budget ranked: sources \(perSource.count, privacy: .public), documents \(documents.count, privacy: .public), chunks \(perSource.values.reduce(0) { $0 + $1.live }, privacy: .public), budgeted \(budgetedCount, privacy: .public), limit \(chunkLimit, privacy: .public), vectors_removed \(removedVectorCount, privacy: .public), elapsed_ms \(Int(Date.now.timeIntervalSince(startedAt) * 1_000), privacy: .public)"
        )
        var summaries: [UUID: EmbeddingBudgetSummary] = [:]
        for (sourceID, counts) in perSource {
            guard let id = UUID(uuidString: sourceID) else { continue }
            summaries[id] = EmbeddingBudgetSummary(chunkLimit: chunkLimit, liveChunkCount: counts.live, budgetedChunkCount: counts.budgeted)
        }
        return summaries
    }

    /// The folder a file-backed source reads, from its stored record.
    private func sourceRootPath(sourceID: String) throws -> String? {
        guard let row = try connection.row("SELECT record_json FROM source_records WHERE source_id = ?", [.text(sourceID)]),
              let record = try? JSONDecoder().decode(ConnectorRecord.self, from: row.data("record_json")),
              let path = record.configuration.localPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// "Live" as the commit verification counts it (neither the chunk nor its
    /// document is soft-deleted), written so SQLite answers from the migration
    /// 14 indexes instead of loading each chunk's document row.
    private static let liveChunkPredicate =
        "c.is_deleted = 0 AND c.document_id NOT IN (SELECT id FROM documents WHERE is_deleted != 0)"

    /// Stores one batch of vectors atomically. A chunk that a concurrent
    /// re-sync removed while its text was being embedded is skipped instead of
    /// failing the batch. Returns the number of vectors stored.
    func saveEmbeddings(_ embeddings: [StoredEmbedding]) throws -> Int {
        try ensureMigrated()
        guard !embeddings.isEmpty else { return 0 }
        var storedCount = 0
        try connection.transaction {
            for embedding in embeddings {
                let chunkIsLive = try connection.integer(
                    "SELECT COUNT(*) FROM chunks WHERE id = ? AND is_deleted = 0",
                    [.text(embedding.chunkID.uuidString)]
                ) > 0
                guard chunkIsLive else { continue }
                try insert(embedding)
                try connection.execute(
                    "DELETE FROM embedding_failures WHERE chunk_id = ?",
                    [.text(embedding.chunkID.uuidString)]
                )
                storedCount += 1
            }
        }
        return storedCount
    }

    /// Sets one chunk aside after the model failed to embed it on its own
    /// while it was embedding other input. The chunk stays out of the embedding
    /// work until `next_eligible_at`, which doubles from `initialRetryDelay` on
    /// every further failure up to `maximumRetryDelay`. The marker goes away
    /// when the chunk is embedded, when its row is replaced (a changed document
    /// gets new chunk rows; chunk text is never edited in place) and when the
    /// index identifier changes. Stores a category and counts, never text.
    /// Returns the number of times this chunk has now failed, or 0 if the chunk
    /// no longer exists.
    @discardableResult
    func recordEmbeddingFailure(
        chunkID: UUID,
        indexIdentifier: String,
        category: String,
        initialRetryDelay: TimeInterval,
        maximumRetryDelay: TimeInterval,
        now: Date = .now
    ) throws -> Int {
        try ensureMigrated()
        var attempts = 0
        try connection.transaction {
            let chunkBinding: [SQLiteValue] = [.text(chunkID.uuidString)]
            guard try connection.integer("SELECT COUNT(*) FROM chunks WHERE id = ?", chunkBinding) > 0 else { return }
            let earlierAttempts = try connection.row(
                "SELECT attempts FROM embedding_failures WHERE chunk_id = ? AND index_identifier = ?",
                [.text(chunkID.uuidString), .text(indexIdentifier)]
            )?.integer("attempts") ?? 0
            attempts = earlierAttempts + 1
            let delay = min(maximumRetryDelay, initialRetryDelay * pow(2, Double(min(attempts - 1, 30))))
            try connection.execute(
                """
                INSERT INTO embedding_failures(chunk_id, index_identifier, attempts, next_eligible_at, category, updated_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(chunk_id) DO UPDATE SET index_identifier = excluded.index_identifier,
                    attempts = excluded.attempts, next_eligible_at = excluded.next_eligible_at,
                    category = excluded.category, updated_at = excluded.updated_at
                """,
                [
                    .text(chunkID.uuidString), .text(indexIdentifier), .integer(attempts),
                    .double(now.addingTimeInterval(max(0, delay)).timeIntervalSince1970),
                    .text(category), .double(now.timeIntervalSince1970)
                ]
            )
        }
        return attempts
    }

    /// Live chunks per source that have no current vector and carry a failure
    /// marker for `indexIdentifier`. With `stillSetAsideAt`, only the markers
    /// whose retry time is after that date. Driven from the marker table, so
    /// it costs nothing when no chunk has ever failed.
    private func setAsideChunkCounts(indexIdentifier: String, stillSetAsideAt date: Date?) throws -> [UUID: Int] {
        var bindings: [SQLiteValue] = [.text(indexIdentifier)]
        var eligibility = ""
        if let date {
            eligibility = "AND f.next_eligible_at > ?"
            bindings.append(.double(date.timeIntervalSince1970))
        }
        let rows = try connection.rows(
            """
            SELECT c.source_id AS source_id, COUNT(*) AS skipped_count
            FROM embedding_failures f
            JOIN chunks c ON c.id = f.chunk_id
            LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = f.index_identifier
            WHERE f.index_identifier = ? \(eligibility)
              AND e.chunk_id IS NULL AND \(Self.liveChunkPredicate)
            GROUP BY c.source_id
            """,
            bindings
        )
        return Dictionary(uniqueKeysWithValues: try rows.map { row in
            (try row.uuid("source_id"), try row.integer("skipped_count"))
        })
    }

    func chunks(ids: [UUID]) throws -> [StoredChunk] {
        try ensureMigrated()
        // One query per 500 IDs, in the order asked for.
        var byID: [UUID: StoredChunk] = [:]
        var start = 0
        while start < ids.count {
            let page = ids[start..<min(ids.count, start + 500)]
            for row in try connection.rows(
                "SELECT id, document_id, source_id, text, start_offset, end_offset, page_number, line_start, line_end FROM chunks WHERE is_deleted = 0 AND id IN (\(Array(repeating: "?", count: page.count).joined(separator: ",")))",
                page.map { .text($0.uuidString) }
            ) {
                let chunk = try StoredChunk(row: row)
                byID[chunk.id] = chunk
            }
            start += page.count
        }
        return ids.compactMap { byID[$0] }
    }

    func chunkIDs(sourceID: UUID, documentExternalIDs: Set<String>) throws -> [UUID] {
        try ensureMigrated()
        guard !documentExternalIDs.isEmpty else { return [] }
        let rows = try connection.rows(
            "SELECT c.id, d.external_id FROM chunks c JOIN documents d ON d.id = c.document_id WHERE c.source_id = ? AND c.is_deleted = 0",
            [.text(sourceID.uuidString)]
        )
        return try rows.compactMap { row in
            documentExternalIDs.contains(try row.text("external_id")) ? try row.uuid("id") : nil
        }
    }

    private static func requiresDocumentReplacement(
        existing: ExistingSourceDocument,
        incoming: StoredDocument
    ) -> Bool {
        existing.contentHash != incoming.contentHash
            || existing.createdAt != incoming.createdAt
            || existing.modifiedAt != incoming.modifiedAt
            || existing.metadata != incoming.metadata
    }

    private func deleteSourceDocument(_ existing: ExistingSourceDocument) throws {
        try deleteSourceDocuments([existing])
    }

    private func deleteSourceDocuments(_ documents: [ExistingSourceDocument]) throws {
        guard !documents.isEmpty else { return }
        try connection.withPreparedStatement(
            """
            DELETE FROM chunks_fts
            WHERE rowid IN (
                SELECT f.id
                FROM chunks c
                JOIN chunks_fts_content f ON f.c0 = c.id
                WHERE c.document_id = ?
            )
            """
        ) { deleteFTS in
            try connection.withPreparedStatement(
                "DELETE FROM relationships WHERE provenance_chunk_id IN (SELECT id FROM chunks WHERE document_id = ?)"
            ) { deleteRelationships in
                try connection.withPreparedStatement(
                    "DELETE FROM mentions WHERE chunk_id IN (SELECT id FROM chunks WHERE document_id = ?)"
                ) { deleteMentions in
                    try connection.withPreparedStatement(
                        "DELETE FROM documents WHERE id = ?"
                    ) { deleteDocument in
                        for document in documents {
                            let binding: [SQLiteValue] = [.text(document.id)]
                            try deleteFTS(binding)
                            try deleteRelationships(binding)
                            try deleteMentions(binding)
                            try deleteDocument(binding)
                        }
                    }
                }
            }
        }
    }

    private func insertSourceDocument(_ document: StoredDocument) throws {
        try insertSourceDocuments([document])
    }

    private func insertSourceDocuments(_ documents: [StoredDocument]) throws {
        guard !documents.isEmpty else { return }
        var chunkers: [UUID: DocumentChunker] = [:]
        for sourceID in Set(documents.map(\.sourceID)) {
            chunkers[sourceID] = try chunker(forSourceID: sourceID)
        }
        try connection.withPreparedStatement(
            Self.insertDocumentSQL
        ) { insertDocument in
            try connection.withPreparedStatement(
                "INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, page_number, line_start, line_end, is_deleted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)"
            ) { insertChunk in
                try connection.withPreparedStatement(Self.insertSearchRowSQL) { insertFTS in
                    for document in documents {
                        let chunker = chunkers[document.sourceID] ?? DocumentChunker()
                        try insertDocument(document.bindings + [.integer(chunker.version)])
                        for chunk in chunker.chunks(for: document) {
                            try insertChunk(chunk.bindings)
                            try insertFTS(Self.searchRowBindings(for: chunk, document: document))
                        }
                    }
                }
            }
        }
    }

    private func sourceContentRevision(sourceID: UUID) throws -> String {
        let entries = try connection.rows(
            "SELECT external_id, content_hash, created_at, modified_at, metadata FROM documents WHERE source_id = ? AND is_deleted = 0",
            [.text(sourceID.uuidString)]
        ).map { row in
            SourceContentRevisionEntry(
                externalID: try row.text("external_id"),
                contentHash: try row.text("content_hash"),
                createdAt: row.optionalDate("created_at"),
                modifiedAt: row.optionalDate("modified_at"),
                metadata: row.stringDictionary("metadata")
            )
        }
        return SourceContentRevision.digest(entries)
    }

    private func replaceSourceDocumentsInTransaction(
        sourceID: UUID,
        documents: [StoredDocument]
    ) throws {
        let existingRows = try connection.rows(
            "SELECT id, external_id, content_hash, created_at, modified_at, metadata FROM documents WHERE source_id = ?",
            [.text(sourceID.uuidString)]
        )
        let existingByExternalID = Dictionary(
            uniqueKeysWithValues: try existingRows.map { row in
                (try row.text("external_id"), ExistingSourceDocument(
                    id: try row.text("id"),
                    contentHash: try row.text("content_hash"),
                    createdAt: row.optionalDate("created_at"),
                    modifiedAt: row.optionalDate("modified_at"),
                    metadata: row.stringDictionary("metadata")
                ))
            }
        )
        let incomingExternalIDs = Set(documents.map(\.externalID))
        let removed = existingByExternalID
            .filter { !incomingExternalIDs.contains($0.key) }
            .map(\.value)
        let changed = documents.filter { document in
            guard let existing = existingByExternalID[document.externalID] else { return true }
            return existing.contentHash != document.contentHash
                || existing.createdAt != document.createdAt
                || existing.modifiedAt != document.modifiedAt
                || existing.metadata != document.metadata
        }

        for existing in removed + changed.compactMap({ existingByExternalID[$0.externalID] }) {
            let chunkIDs = try connection.rows(
                "SELECT id FROM chunks WHERE document_id = ?",
                [.text(existing.id)]
            ).compactMap { try? $0.text("id") }
            for chunkID in chunkIDs {
                try deleteGraphFacts(provenanceChunkID: chunkID)
                try deleteFTSRow(chunkID: chunkID)
            }
            try connection.execute(
                "DELETE FROM documents WHERE id = ?",
                [.text(existing.id)]
            )
        }

        let chunker = try chunker(forSourceID: sourceID)
        for document in changed {
            try connection.execute(
                Self.insertDocumentSQL,
                document.bindings + [.integer(chunker.version)]
            )
            for chunk in chunker.chunks(for: document) {
                try connection.execute(
                    "INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, page_number, line_start, line_end, is_deleted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)",
                    chunk.bindings
                )
                try connection.execute(
                    Self.insertSearchRowSQL,
                    Self.searchRowBindings(for: chunk, document: document)
                )
            }
        }
    }

    /// Sources that still hold documents chunked by an older `DocumentChunker`.
    /// They stay searchable on their old chunks until their next sync commits.
    func sourceIDsWithOutdatedChunks() throws -> Set<UUID> {
        try ensureMigrated()
        var outdated = Set<UUID>()
        // Each kind has its own current version, so a change to how one kind
        // is split re-chunks that kind alone. One probe of
        // `documents_chunker_version_index` per source, so launch never reads
        // document bodies to find out nothing is outdated.
        for source in try connection.rows("SELECT id, kind FROM sources") {
            let sourceID = try source.text("id")
            let current = DocumentChunker.version(forSourceKind: try source.text("kind"))
            let isOutdated = try connection.row(
                "SELECT 1 AS outdated FROM documents WHERE source_id = ?1 AND (chunker_version < ?2 OR chunker_version > ?2) LIMIT 1",
                [.text(sourceID), .integer(current)]
            ) != nil
            if isOutdated, let id = UUID(uuidString: sourceID) { outdated.insert(id) }
        }
        return outdated
    }

    /// Re-chunks the documents of one source that a commit left untouched but
    /// that were split by an older `DocumentChunker`. Runs inside the commit's
    /// transaction, before its verification, so the source moves from one
    /// verified generation to the next without a gap.
    private func rechunkOutdatedDocuments(sourceID: UUID) throws {
        let chunker = try chunker(forSourceID: sourceID)
        var checkedCount = 0
        var replacedCount = 0
        defer {
            if checkedCount > 0 {
                logger.notice(
                    "Rechunk for chunker version \(chunker.version, privacy: .public): documents \(checkedCount, privacy: .public), replaced \(replacedCount, privacy: .public)"
                )
            }
        }
        while true {
            // Each pass marks its documents current, so the same query pages
            // through the source. The two ranges keep it on
            // `documents_chunker_version_index`: a commit with nothing
            // outdated costs one index probe. Only identifiers are paged;
            // bodies are loaded one at a time, since a single file can be
            // megabytes.
            let documentIDs = try connection.rows(
                """
                SELECT id
                FROM documents
                WHERE source_id = ?1 AND (chunker_version < ?2 OR chunker_version > ?2)
                LIMIT 500
                """,
                [.text(sourceID.uuidString), .integer(chunker.version)]
            ).map { try $0.uuid("id") }
            guard !documentIDs.isEmpty else { return }
            for id in documentIDs {
                let documentID: [SQLiteValue] = [.text(id.uuidString)]
                guard let document = try document(id: id) else { continue }
                let chunks = chunker.chunks(for: document)
                let existingChunkIDs = try connection.rows(
                    "SELECT id FROM chunks WHERE document_id = ?",
                    documentID
                ).map { try $0.text("id") }
                // A document that still splits the same way keeps its chunks,
                // and with them its embeddings and graph facts.
                checkedCount += 1
                if Set(existingChunkIDs) != Set(chunks.map(\.id.uuidString)) {
                    replacedCount += 1
                    for chunkID in existingChunkIDs {
                        try deleteGraphFacts(provenanceChunkID: chunkID)
                        try deleteFTSRow(chunkID: chunkID)
                    }
                    // Embeddings of the removed chunks go with them through
                    // their foreign key.
                    try connection.execute("DELETE FROM chunks WHERE document_id = ?", documentID)
                    for chunk in chunks {
                        try connection.execute(
                            "INSERT INTO chunks(id, document_id, source_id, text, start_offset, end_offset, page_number, line_start, line_end, is_deleted) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)",
                            chunk.bindings
                        )
                        try connection.execute(
                            Self.insertSearchRowSQL,
                            Self.searchRowBindings(for: chunk, document: document)
                        )
                    }
                }
                try connection.execute(
                    "UPDATE documents SET chunker_version = ? WHERE id = ?",
                    [.integer(chunker.version)] + documentID
                )
            }
        }
    }

    private func sourceIndexCounts(sourceID: UUID) throws -> SourceIndexCounts {
        let sourceBinding: [SQLiteValue] = [.text(sourceID.uuidString)]
        return try SourceIndexCounts(
            documentCount: connection.integer(
                "SELECT COUNT(*) FROM documents WHERE source_id = ? AND is_deleted = 0",
                sourceBinding
            ),
            chunkCount: connection.integer(
                """
                SELECT COUNT(*)
                FROM chunks c
                JOIN documents d ON d.id = c.document_id
                WHERE c.source_id = ? AND c.is_deleted = 0 AND d.is_deleted = 0
                """,
                sourceBinding
            ),
            ftsCount: connection.integer(
                """
                SELECT COUNT(*)
                FROM chunks c
                JOIN documents d ON d.id = c.document_id
                JOIN chunks_fts_content f ON f.c0 = c.id
                WHERE c.source_id = ? AND c.is_deleted = 0 AND d.is_deleted = 0
                """,
                sourceBinding
            )
        )
    }

    private func deleteFTSRow(chunkID: String) throws {
        try connection.execute(
            "DELETE FROM chunks_fts WHERE rowid IN (SELECT id FROM chunks_fts_content WHERE c0 = ?)",
            [.text(chunkID)]
        )
    }

    /// Stores a chunk's vector, replacing any it had. Callers run it inside
    /// a transaction. A replaced vector is deleted and inserted again rather
    /// than updated, so it gets a new row ID: the in-memory index then sees
    /// one removal and one addition instead of having to reread the source.
    private func insert(_ embedding: StoredEmbedding) throws {
        try connection.execute("DELETE FROM embeddings WHERE chunk_id = ?", [.text(embedding.chunkID.uuidString)])
        try connection.execute(
            """
            INSERT INTO embeddings(chunk_id, source_id, index_identifier, updated_at, vector)
            VALUES (?, (SELECT source_id FROM chunks WHERE id = ?), ?, ?, ?)
            """,
            [
                .text(embedding.chunkID.uuidString), .text(embedding.chunkID.uuidString),
                .text(embedding.indexIdentifier), .double(embedding.updatedAt.timeIntervalSince1970),
                .blob(EmbeddingVectorCodec.encode(embedding.vector))
            ]
        )
    }

    private func deleteGraphFacts(provenanceChunkID: String) throws {
        try connection.execute("DELETE FROM relationships WHERE provenance_chunk_id = ?", [.text(provenanceChunkID)])
        try connection.execute("DELETE FROM mentions WHERE chunk_id = ?", [.text(provenanceChunkID)])
    }

    private func deleteGraphFacts(provenanceChunkID: UUID) throws { try deleteGraphFacts(provenanceChunkID: provenanceChunkID.uuidString) }
    private func graphEntity(_ row: SQLiteRow) throws -> GraphEntity { try GraphEntity(id: row.uuid("id"), sourceID: row.uuid("source_id"), type: GraphEntityType(rawValue: row.text("type")) ?? .topic, name: row.text("name"), confidence: row.double("confidence")) }

    private func insert(_ conversation: StoredConversation) throws {
        try connection.execute(
            "INSERT INTO conversations(id, title, greeting, model_identifier, created_at, updated_at, is_archived, is_pinned) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            [.text(conversation.id.uuidString), .text(conversation.title), .text(conversation.greeting), .text(conversation.modelIdentifier), .double(conversation.createdAt.timeIntervalSince1970), .double(conversation.updatedAt.timeIntervalSince1970), .integer(conversation.isArchived ? 1 : 0), .integer(conversation.isPinned ? 1 : 0)]
        )
    }

    private func insert(_ message: StoredMessage) throws {
        try connection.execute(
            "INSERT INTO messages(id, conversation_id, role, text, created_at, grounding_source_ids, grounding_chunk_ids) VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
                .text(message.id.uuidString),
                .text(message.conversationID.uuidString),
                .text(message.role.rawValue),
                .text(message.text),
                .double(message.createdAt.timeIntervalSince1970),
                .blob(try JSONEncoder().encode(message.groundingEntries)),
                .blob(try JSONEncoder().encode(message.groundingChunkIDs.map(\.uuidString)))
            ]
        )
    }

    /// Bound with `StoredDocument.bindings` and then the chunker version the
    /// document's chunks are split by.
    private static let insertDocumentSQL = "INSERT INTO documents(id, source_id, external_id, title, text, source_label, content_hash, created_at, modified_at, is_deleted, metadata, chunker_version) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"

    fileprivate static let insertSearchRowSQL = "INSERT INTO chunks_fts(chunk_id, title, body, meta) VALUES (?, ?, ?, ?)"

    private static func searchRowBindings(for chunk: StoredChunk, document: StoredDocument) -> [SQLiteValue] {
        searchRowBindings(chunkID: chunk.id.uuidString, fields: LexicalIndexFields(chunk: chunk, document: document))
    }

    fileprivate static func searchRowBindings(chunkID: String, fields: LexicalIndexFields) -> [SQLiteValue] {
        [.text(chunkID), .text(fields.title), .text(fields.body), .text(fields.meta)]
    }

    nonisolated private static func isSafeMetadataKey(_ key: String) -> Bool {
        !key.isEmpty && key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private func ensureMigrated() throws {
        if schemaVersion != Self.currentSchemaVersion { try migrate() }
    }

    private static func defaultURL() -> URL {
        AppDataFolder.url.appendingPathComponent("macbrain.sqlite")
    }
}

private struct ExistingSourceDocument {
    let id: String
    let contentHash: String
    let createdAt: Date?
    let modifiedAt: Date?
    let metadata: [String: String]
}

private struct SourceIndexCounts {
    let documentCount: Int
    let chunkCount: Int
    let ftsCount: Int
}

private struct DatabaseMigration {
    let version: Int
    let statements: [String]
    /// Work SQL alone cannot express, run in the migration's transaction
    /// after its statements.
    var afterStatements: (@Sendable (SQLiteConnection) throws -> Void)?
}

/// Fills an empty `chunks_fts` from the stored chunks and their documents,
/// with the same columns a newly indexed chunk gets.
/// Migration 29's column, added only when missing: a file whose schema
/// version was set back by hand may already have it.
private func addResponseCacheChunkIDs(_ connection: SQLiteConnection) throws {
    let existing = try connection.integer(
        "SELECT COUNT(*) FROM pragma_table_info('response_cache') WHERE name = 'cited_chunk_ids'"
    )
    guard existing == 0 else { return }
    try connection.execute("ALTER TABLE response_cache ADD COLUMN cited_chunk_ids BLOB NOT NULL DEFAULT X'5B5D'")
}

private func rebuildChunkSearchIndex(_ connection: SQLiteConnection) throws {
    var lastRowID = 0
    while true {
        let rows = try connection.rows(
            """
            SELECT c.rowid AS chunk_rowid, c.id, c.text, d.title, d.metadata
            FROM chunks c
            JOIN documents d ON d.id = c.document_id
            WHERE c.rowid > ?
            ORDER BY c.rowid
            LIMIT 500
            """,
            [.integer(lastRowID)]
        )
        guard let last = rows.last else { return }
        try connection.withPreparedStatement(MacBrainDatabase.insertSearchRowSQL) { insert in
            for row in rows {
                try insert(MacBrainDatabase.searchRowBindings(
                    chunkID: try row.text("id"),
                    fields: LexicalIndexFields(
                        chunkText: try row.text("text"),
                        documentTitle: try row.text("title"),
                        metadata: row.stringDictionary("metadata")
                    )
                ))
            }
        }
        lastRowID = try last.integer("chunk_rowid")
    }
}

/// Moves the fingerprints every stored record carries into
/// `source_file_fingerprints` and rewrites the record without them.
///
/// It reads the JSON as plain objects rather than through `ConnectorRecord`,
/// so the migration keeps meaning the same thing if that type changes. A
/// fingerprint it cannot read is dropped, which only makes the next scan read
/// that one file again.
private func moveFileFingerprintsOutOfRecordJSON(_ connection: SQLiteConnection) throws {
    let rows = try connection.rows("SELECT source_id, record_json FROM source_records")
    try connection.withPreparedStatement(MacBrainDatabase.upsertFileFingerprintSQL) { upsert in
        for row in rows {
            let sourceID = try row.text("source_id")
            guard var record = try JSONSerialization.jsonObject(with: row.data("record_json")) as? [String: Any],
                  var configuration = record["configuration"] as? [String: Any],
                  let fingerprints = configuration["fileFingerprints"] as? [String: Any],
                  !fingerprints.isEmpty else {
                continue
            }
            for (key, value) in fingerprints {
                guard let fields = value as? [String: Any],
                      let byteCount = fields["byteCount"] as? NSNumber,
                      let documentExternalIDs = fields["documentExternalIDs"] as? [String] else {
                    continue
                }
                let modifiedAt: Date?
                switch fields["modifiedAt"] {
                case nil:
                    modifiedAt = nil
                case let seconds as NSNumber:
                    modifiedAt = Date(timeIntervalSinceReferenceDate: seconds.doubleValue)
                default:
                    continue
                }
                try upsert(try MacBrainDatabase.fileFingerprintBindings(
                    sourceID: sourceID,
                    key: key,
                    fingerprint: FileFingerprint(
                        byteCount: byteCount.int64Value,
                        modifiedAt: modifiedAt,
                        documentExternalIDs: documentExternalIDs
                    )
                ))
            }
            configuration["fileFingerprints"] = [String: Any]()
            record["configuration"] = configuration
            try connection.execute(
                "UPDATE source_records SET record_json = ? WHERE source_id = ?",
                [.blob(try JSONSerialization.data(withJSONObject: record)), .text(sourceID)]
            )
        }
    }
}

private let migrations: [DatabaseMigration] = [
    DatabaseMigration(version: 1, statements: [
        "PRAGMA foreign_keys = ON",
        "CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, applied_at REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS sources (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, display_name TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS documents (id TEXT PRIMARY KEY NOT NULL, source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, external_id TEXT NOT NULL, title TEXT NOT NULL, text TEXT NOT NULL, source_label TEXT NOT NULL, content_hash TEXT NOT NULL, created_at REAL, modified_at REAL, is_deleted INTEGER NOT NULL DEFAULT 0, metadata BLOB NOT NULL, UNIQUE(source_id, external_id))",
        "CREATE TABLE IF NOT EXISTS chunks (id TEXT PRIMARY KEY NOT NULL, document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE, source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, text TEXT NOT NULL, start_offset INTEGER NOT NULL, end_offset INTEGER NOT NULL, page_number INTEGER, line_start INTEGER, line_end INTEGER, is_deleted INTEGER NOT NULL DEFAULT 0)",
        "CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(chunk_id UNINDEXED, normalized_text)",
        "CREATE TABLE IF NOT EXISTS embeddings (chunk_id TEXT PRIMARY KEY NOT NULL REFERENCES chunks(id) ON DELETE CASCADE, vector BLOB NOT NULL, index_identifier TEXT NOT NULL, updated_at REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS conversations (id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, greeting TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, is_archived INTEGER NOT NULL DEFAULT 0)",
        "CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY NOT NULL, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE, role TEXT NOT NULL, text TEXT NOT NULL, created_at REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS memories (id TEXT PRIMARY KEY NOT NULL, owner_id TEXT NOT NULL, text TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS entities (id TEXT PRIMARY KEY NOT NULL, source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, type TEXT NOT NULL, name TEXT NOT NULL, created_at REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS entity_aliases (entity_id TEXT NOT NULL REFERENCES entities(id) ON DELETE CASCADE, alias TEXT NOT NULL, PRIMARY KEY(entity_id, alias))",
        "CREATE TABLE IF NOT EXISTS mentions (id TEXT PRIMARY KEY NOT NULL, entity_id TEXT NOT NULL REFERENCES entities(id) ON DELETE CASCADE, chunk_id TEXT NOT NULL REFERENCES chunks(id) ON DELETE CASCADE, start_offset INTEGER NOT NULL, end_offset INTEGER NOT NULL, confidence REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS relationships (id TEXT PRIMARY KEY NOT NULL, from_entity_id TEXT NOT NULL REFERENCES entities(id) ON DELETE CASCADE, to_entity_id TEXT NOT NULL REFERENCES entities(id) ON DELETE CASCADE, type TEXT NOT NULL, provenance_chunk_id TEXT REFERENCES chunks(id) ON DELETE SET NULL, confidence REAL NOT NULL)",
        "CREATE TABLE IF NOT EXISTS indexing_jobs (id TEXT PRIMARY KEY NOT NULL, source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, state TEXT NOT NULL, detail TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL)"
    ]),
    DatabaseMigration(version: 2, statements: [
        "CREATE INDEX IF NOT EXISTS documents_source_hash_index ON documents(source_id, content_hash)",
        "CREATE INDEX IF NOT EXISTS documents_modified_index ON documents(modified_at)",
        "CREATE INDEX IF NOT EXISTS chunks_source_index ON chunks(source_id)",
        "CREATE INDEX IF NOT EXISTS messages_conversation_time_index ON messages(conversation_id, created_at)",
        "CREATE INDEX IF NOT EXISTS memories_owner_time_index ON memories(owner_id, updated_at)",
        "CREATE INDEX IF NOT EXISTS entities_name_index ON entities(name)",
        "CREATE INDEX IF NOT EXISTS relationships_endpoints_index ON relationships(from_entity_id, to_entity_id)",
        "CREATE INDEX IF NOT EXISTS jobs_source_state_index ON indexing_jobs(source_id, state)"
    ]),
    DatabaseMigration(version: 3, statements: [
        "ALTER TABLE conversations ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0"
    ]),
    DatabaseMigration(version: 4, statements: [
        "CREATE TABLE IF NOT EXISTS source_records (source_id TEXT PRIMARY KEY NOT NULL REFERENCES sources(id) ON DELETE CASCADE, record_json BLOB NOT NULL)"
    ]),
    DatabaseMigration(version: 5, statements: [
        "ALTER TABLE indexing_jobs ADD COLUMN kind TEXT NOT NULL DEFAULT 'embedding'",
        "ALTER TABLE indexing_jobs ADD COLUMN chunk_ids BLOB",
        "ALTER TABLE indexing_jobs ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0"
    ]),
    DatabaseMigration(version: 6, statements: [
        "CREATE TABLE IF NOT EXISTS response_cache (cache_key TEXT PRIMARY KEY NOT NULL, response TEXT NOT NULL, model TEXT NOT NULL, source_revision TEXT NOT NULL, created_at REAL NOT NULL, accessed_at REAL NOT NULL)",
        "CREATE INDEX IF NOT EXISTS response_cache_accessed_index ON response_cache(accessed_at)"
    ]),
    DatabaseMigration(version: 7, statements: [
        "DELETE FROM chunks_fts",
        "INSERT INTO chunks_fts(chunk_id, normalized_text) SELECT c.id, lower(d.title || ' ' || d.source_label || ' ' || d.external_id || ' ' || CAST(d.metadata AS TEXT) || ' ' || c.text) FROM chunks c JOIN documents d ON d.id = c.document_id WHERE c.is_deleted = 0 AND d.is_deleted = 0"
    ]),
    DatabaseMigration(version: 8, statements: [
        "ALTER TABLE conversations ADD COLUMN model_identifier TEXT NOT NULL DEFAULT 'local'"
    ]),
    DatabaseMigration(version: 9, statements: [
        "ALTER TABLE entities ADD COLUMN confidence REAL NOT NULL DEFAULT 1.0",
        "ALTER TABLE entity_aliases ADD COLUMN confidence REAL NOT NULL DEFAULT 1.0",
        "CREATE INDEX IF NOT EXISTS mentions_chunk_index ON mentions(chunk_id)",
        "CREATE INDEX IF NOT EXISTS relationships_provenance_index ON relationships(provenance_chunk_id)"
    ]),
    DatabaseMigration(version: 10, statements: [
        "ALTER TABLE messages ADD COLUMN grounding_source_ids BLOB NOT NULL DEFAULT X'5B5D'"
    ]),
    DatabaseMigration(version: 11, statements: [
        "CREATE TABLE IF NOT EXISTS source_index_state (source_id TEXT PRIMARY KEY NOT NULL REFERENCES sources(id) ON DELETE CASCADE, document_count INTEGER NOT NULL, chunk_count INTEGER NOT NULL, content_revision TEXT NOT NULL, initial_sync_completed INTEGER NOT NULL, last_successful_sync REAL, last_verified_at REAL, last_error TEXT)",
        "CREATE TABLE IF NOT EXISTS app_metadata (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)"
    ]),
    DatabaseMigration(version: 12, statements: [
        "CREATE INDEX IF NOT EXISTS chunks_fts_content_chunk_id_index ON chunks_fts_content(c0)"
    ]),
    DatabaseMigration(version: 13, statements: [
        "CREATE INDEX IF NOT EXISTS chunks_document_index ON chunks(document_id)"
    ]),
    // Covering indexes for the embedding backfill and coverage counts, which
    // run after every sync commit. Without them each check reads every chunk's
    // text, every document body and every stored vector. The queries do not
    // name these indexes, so they stay correct (only slower) if one is dropped.
    DatabaseMigration(version: 14, statements: [
        "CREATE INDEX IF NOT EXISTS embeddings_identifier_chunk_index ON embeddings(index_identifier, chunk_id)",
        "CREATE INDEX IF NOT EXISTS chunks_live_source_index ON chunks(source_id, id, document_id) WHERE is_deleted = 0",
        "CREATE INDEX IF NOT EXISTS documents_deleted_index ON documents(id) WHERE is_deleted != 0"
    ]),
    // Keyword index with stemming and separate title, body and metadata-value
    // columns. Existing chunks are re-indexed in place so every source stays
    // searchable; `chunker_version` 1 marks them for re-chunking at their
    // source's next sync. The two ordinary indexes let a search resolve its
    // permitted sources, and a commit find outdated documents, without
    // reading chunk or document bodies.
    DatabaseMigration(
        version: 15,
        statements: [
            "DROP TABLE IF EXISTS chunks_fts",
            "CREATE VIRTUAL TABLE chunks_fts USING fts5(chunk_id UNINDEXED, title, body, meta, tokenize='porter unicode61 remove_diacritics 2')",
            "CREATE INDEX IF NOT EXISTS chunks_fts_content_chunk_id_index ON chunks_fts_content(c0)",
            "ALTER TABLE documents ADD COLUMN chunker_version INTEGER NOT NULL DEFAULT 1",
            "CREATE INDEX IF NOT EXISTS documents_chunker_version_index ON documents(source_id, chunker_version)",
            "CREATE INDEX IF NOT EXISTS chunks_source_chunk_index ON chunks(source_id, id)"
        ],
        afterStatements: rebuildChunkSearchIndex
    ),
    // Chunks the embedding model could not embed on their own. One row per
    // chunk, removed with the chunk. Holds a category and counts, never text.
    DatabaseMigration(version: 23, statements: [
        "CREATE TABLE IF NOT EXISTS embedding_failures (chunk_id TEXT PRIMARY KEY NOT NULL REFERENCES chunks(id) ON DELETE CASCADE, index_identifier TEXT NOT NULL, attempts INTEGER NOT NULL, next_eligible_at REAL NOT NULL, category TEXT NOT NULL, updated_at REAL NOT NULL)"
    ]),
    // File fingerprints move out of `source_records.record_json` into rows of
    // their own, keyed by source and by whatever the connector fingerprints
    // (a file path, or an item identifier).
    DatabaseMigration(
        version: 24,
        statements: [
            "CREATE TABLE IF NOT EXISTS source_file_fingerprints (source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, fingerprint_key TEXT NOT NULL, byte_count INTEGER NOT NULL, modified_at REAL, document_external_ids BLOB, PRIMARY KEY (source_id, fingerprint_key)) WITHOUT ROWID"
        ],
        afterStatements: moveFileFingerprintsOutOfRecordJSON
    ),
    // Vector storage format `f32le-unit-v1`: raw little-endian Float32, unit
    // length. The old rows held JSON arrays embedded without task prefixes or
    // headers; none of them can be searched any more, so the table is rebuilt
    // empty and the embedding backfill refills it.
    // - `id` is AUTOINCREMENT: never reused, so every stored vector has an ID
    //   no earlier vector had. A vector is replaced by deleting its row and
    //   inserting a new one, so the in-memory index can read "everything
    //   added since" from a cursor and find deleted rows by comparing IDs.
    // - `source_id` lets vectors be read per source without touching `chunks`.
    // - `vector` is the last column, so the others are read without it.
    // - The triggers keep change counters per source and index identifier
    //   that the in-memory index checks before each search: `revision` on any
    //   change, `removals` when a row is deleted (or moved away by an update),
    //   `rewrites` when an update changes a row in place. They also fire for
    //   deletes cascaded from chunks, documents and sources.
    DatabaseMigration(version: 25, statements: [
        "DROP TABLE IF EXISTS embeddings",
        "CREATE TABLE embeddings (id INTEGER PRIMARY KEY AUTOINCREMENT, chunk_id TEXT NOT NULL UNIQUE REFERENCES chunks(id) ON DELETE CASCADE, source_id TEXT NOT NULL, index_identifier TEXT NOT NULL, updated_at REAL NOT NULL, vector BLOB NOT NULL)",
        "CREATE INDEX IF NOT EXISTS embeddings_identifier_chunk_index ON embeddings(index_identifier, chunk_id)",
        "CREATE INDEX IF NOT EXISTS embeddings_identifier_source_index ON embeddings(index_identifier, source_id)",
        "CREATE TABLE IF NOT EXISTS embedding_revisions (source_id TEXT NOT NULL, index_identifier TEXT NOT NULL, revision INTEGER NOT NULL, removals INTEGER NOT NULL, rewrites INTEGER NOT NULL, PRIMARY KEY (source_id, index_identifier)) WITHOUT ROWID",
        """
        CREATE TRIGGER IF NOT EXISTS embeddings_revision_after_insert AFTER INSERT ON embeddings BEGIN
            INSERT INTO embedding_revisions(source_id, index_identifier, revision, removals, rewrites)
            VALUES (NEW.source_id, NEW.index_identifier, 1, 0, 0)
            ON CONFLICT(source_id, index_identifier) DO UPDATE SET revision = revision + 1;
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS embeddings_revision_after_update AFTER UPDATE ON embeddings BEGIN
            INSERT INTO embedding_revisions(source_id, index_identifier, revision, removals, rewrites)
            VALUES (OLD.source_id, OLD.index_identifier, 1, 1, (NEW.source_id IS OLD.source_id AND NEW.index_identifier IS OLD.index_identifier))
            ON CONFLICT(source_id, index_identifier) DO UPDATE SET revision = revision + 1, removals = removals + 1,
                rewrites = rewrites + (NEW.source_id IS OLD.source_id AND NEW.index_identifier IS OLD.index_identifier);
            INSERT INTO embedding_revisions(source_id, index_identifier, revision, removals, rewrites)
            SELECT NEW.source_id, NEW.index_identifier, 1, 0, 1
            WHERE NEW.source_id IS NOT OLD.source_id OR NEW.index_identifier IS NOT OLD.index_identifier
            ON CONFLICT(source_id, index_identifier) DO UPDATE SET revision = revision + 1, rewrites = rewrites + 1;
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS embeddings_revision_after_delete AFTER DELETE ON embeddings BEGIN
            INSERT INTO embedding_revisions(source_id, index_identifier, revision, removals, rewrites)
            VALUES (OLD.source_id, OLD.index_identifier, 1, 1, 0)
            ON CONFLICT(source_id, index_identifier) DO UPDATE SET revision = revision + 1, removals = removals + 1;
        END
        """
    ]),
    // The index chunks an assistant answer cited, as a JSON array of chunk
    // IDs, so a follow-up can retrieve the same source text again (Task 2;
    // 26 and 27 are reserved for lanes that merge later).
    DatabaseMigration(version: 28, statements: [
        "ALTER TABLE messages ADD COLUMN grounding_chunk_ids BLOB NOT NULL DEFAULT X'5B5D'"
    ]),
    // Every cached answer was written by the pipeline before the answer-
    // accuracy changes, without a date in its prompt; none may be replayed.
    // `ResponseCacheKey.pipelineVersion` keeps them from matching anyway.
    // A cached answer now keeps the index chunks it cites (a JSON array of
    // chunk IDs), so a replay grounds a follow-up like a fresh answer.
    DatabaseMigration(
        version: 29,
        statements: ["DELETE FROM response_cache"],
        afterStatements: addResponseCacheChunkIDs
    ),
    // Index size control for large folders (Task C4).
    // - `scan_note`: what the folder rules did with a file when it was last
    //   read (left out for its content, or cut at the chunk cap), so an
    //   unchanged file is counted without being read again.
    // - `processed_chunk_count`: how far a paged graph-extraction job got.
    // - `embedding_priority`: each ranked document's place in its source's
    //   embedding order and whether it fits the source's embedding budget.
    //   Removed with the document.
    // - `embedding_budgets`: the content revision, limit and counts a source
    //   was last ranked at, so ranking reruns only when one of them changes.
    // - `documents_embedding_priority_index` covers what ranking reads, so it
    //   never walks document text.
    //   The two columns are added only where missing, like the tables.
    DatabaseMigration(version: 30, statements: [
        "CREATE TABLE IF NOT EXISTS embedding_priority (document_id TEXT PRIMARY KEY NOT NULL REFERENCES documents(id) ON DELETE CASCADE, source_id TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE, priority INTEGER NOT NULL, external_id TEXT NOT NULL, within_budget INTEGER NOT NULL) WITHOUT ROWID",
        "CREATE INDEX IF NOT EXISTS embedding_priority_order_index ON embedding_priority(source_id, within_budget, priority, external_id)",
        "CREATE TABLE IF NOT EXISTS embedding_budgets (source_id TEXT PRIMARY KEY NOT NULL REFERENCES sources(id) ON DELETE CASCADE, content_revision TEXT NOT NULL, chunk_limit INTEGER NOT NULL, live_chunk_count INTEGER NOT NULL, budgeted_chunk_count INTEGER NOT NULL, updated_at REAL NOT NULL)",
        "CREATE INDEX IF NOT EXISTS documents_embedding_priority_index ON documents(source_id, is_deleted, id, external_id, modified_at)"
    ], afterStatements: { connection in
        try addColumnIfMissing("scan_note", definition: "TEXT", to: "source_file_fingerprints", connection)
        try addColumnIfMissing("processed_chunk_count", definition: "INTEGER NOT NULL DEFAULT 0", to: "indexing_jobs", connection)
        try replaceGraphFactsWithRandomIdentifiers(connection)
    })
]

/// Graph facts saved before IDs were derived from what they describe carry
/// random IDs, so the same entity exists once per extraction run and paged
/// extraction would only add more copies. They are removed (mentions,
/// aliases and relationships go with their entity) and each affected source
/// gets one graph-extraction job over its live chunks, which saves them again
/// under the derived IDs.
private func replaceGraphFactsWithRandomIdentifiers(_ connection: SQLiteConnection) throws {
    var affectedSources = Set<String>()
    try connection.withPreparedStatement("DELETE FROM entities WHERE id = ?") { delete in
        for row in try connection.rows("SELECT id, source_id, type, name FROM entities") {
            guard let sourceID = UUID(uuidString: try row.text("source_id")) else { continue }
            let expected = DeterministicGraphExtractor.entityID(
                sourceID: sourceID, type: try row.text("type"), name: try row.text("name")
            )
            guard UUID(uuidString: try row.text("id")) != expected else { continue }
            try delete([.text(try row.text("id"))])
            affectedSources.insert(try row.text("source_id"))
        }
    }
    let now = Date.now.timeIntervalSince1970
    for sourceID in affectedSources.sorted() {
        try connection.execute(
            """
            INSERT INTO indexing_jobs(id, source_id, state, detail, created_at, updated_at, kind, chunk_ids, attempts, processed_chunk_count)
            SELECT ?, ?, 'pending', 'Re-extracting graph facts under stable identifiers.', ?, ?, 'graphExtraction',
                   CAST(json_group_array(c.id) AS BLOB), 0, 0
            FROM chunks c WHERE c.source_id = ? AND c.is_deleted = 0
            HAVING COUNT(*) > 0
            """,
            [.text(UUID().uuidString), .text(sourceID), .double(now), .double(now), .text(sourceID)]
        )
    }
}

private func addColumnIfMissing(_ column: String, definition: String, to table: String, _ connection: SQLiteConnection) throws {
    let existing = try connection.rows("PRAGMA table_info(\(table))").map { try $0.text("name") }
    guard !existing.contains(column) else { return }
    try connection.execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
}

private enum SQLiteValue {
    case integer(Int)
    case double(Double)
    case text(String)
    case blob(Data)
    case null
}

private final class SQLiteConnection: @unchecked Sendable {
    private var handle: OpaquePointer?
    /// Whether `LexicalRankFunction` is installed on this connection.
    private(set) var hasLexicalRankFunction = false

    init(url: URL, installsLexicalRankFunction: Bool) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let database else {
            throw MacBrainDatabaseError.openFailed("MacBrain could not open its local database.")
        }
        handle = database
        // Connector scans deliberately fan out in parallel, while SQLite permits
        // one writer at a time. Wait within the connector's bounded sync window
        // instead of failing the losing writer immediately with `database is locked`.
        guard sqlite3_busy_timeout(database, 120_000) == SQLITE_OK else {
            throw MacBrainDatabaseError.openFailed("MacBrain could not configure its local database.")
        }
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA journal_mode = WAL")
        if installsLexicalRankFunction {
            hasLexicalRankFunction = LexicalRankFunction.register(on: database)
            if !hasLexicalRankFunction {
                // Search still works, ranked by the built-in bm25(); this
                // line is how anyone finds out the ranking is the weaker one.
                Logger(subsystem: "com.macbrain.app", category: "connector-index")
                    .error("Keyword ranking function could not be installed; falling back to built-in bm25")
            }
        }
    }

    deinit { sqlite3_close(handle) }

    var isInTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func execute(_ sql: String, _ values: [SQLiteValue] = []) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement)
        while true {
            let state = sqlite3_step(statement)
            if state == SQLITE_DONE { return }
            guard state == SQLITE_ROW else { throw error() }
        }
    }

    func withPreparedStatement<Result>(
        _ sql: String,
        _ body: (_ execute: ([SQLiteValue]) throws -> Void) throws -> Result
    ) throws -> Result {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        let execute: ([SQLiteValue]) throws -> Void = { [self] values in
            guard sqlite3_reset(statement) == SQLITE_OK,
                  sqlite3_clear_bindings(statement) == SQLITE_OK else {
                throw error()
            }
            try bind(values, to: statement)
            while true {
                let state = sqlite3_step(statement)
                if state == SQLITE_DONE { return }
                guard state == SQLITE_ROW else { throw error() }
            }
        }
        return try body(execute)
    }

    func row(_ sql: String, _ values: [SQLiteValue] = []) throws -> SQLiteRow? {
        try rows(sql, values).first
    }

    func rows(_ sql: String, _ values: [SQLiteValue] = []) throws -> [SQLiteRow] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement)
        var result: [SQLiteRow] = []
        while true {
            let state = sqlite3_step(statement)
            if state == SQLITE_DONE { return result }
            guard state == SQLITE_ROW else { throw error() }
            var values: [String: SQLiteValue] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: values[name] = .integer(Int(sqlite3_column_int64(statement, index)))
                case SQLITE_FLOAT: values[name] = .double(sqlite3_column_double(statement, index))
                case SQLITE_TEXT: values[name] = .text(String(cString: sqlite3_column_text(statement, index)))
                case SQLITE_BLOB:
                    let bytes = sqlite3_column_blob(statement, index)
                    values[name] = .blob(Data(bytes: bytes!, count: Int(sqlite3_column_bytes(statement, index))))
                default: values[name] = .null
                }
            }
            result.append(SQLiteRow(values: values))
        }
    }

    /// Steps a query and hands each row's statement to `body`, which reads the
    /// columns it needs with the `sqlite3_column_*` functions. For bulk reads
    /// where a dictionary and a `Data` copy per row would dominate.
    func forEachRow(
        _ sql: String,
        _ values: [SQLiteValue] = [],
        _ body: (OpaquePointer) throws -> Void
    ) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement)
        while true {
            let state = sqlite3_step(statement)
            if state == SQLITE_DONE { return }
            guard state == SQLITE_ROW else { throw error() }
            try body(statement)
        }
    }

    func integer(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int {
        guard let row = try row(sql, values), let value = row.values.values.first else { return 0 }
        switch value { case .integer(let number): return number; case .double(let number): return Int(number); default: return 0 }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error() }
        return statement
    }

    private func bind(_ values: [SQLiteValue], to statement: OpaquePointer) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .integer(let number): result = sqlite3_bind_int64(statement, index, sqlite3_int64(number))
            case .double(let number): result = sqlite3_bind_double(statement, index, number)
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, SQLITE_TRANSIENT)
            case .blob(let data): result = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
            case .null: result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw error() }
        }
    }

    private func error() -> MacBrainDatabaseError {
        MacBrainDatabaseError.sqlite(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "MacBrain database error.")
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private struct SQLiteRow {
    fileprivate let values: [String: SQLiteValue]

    func text(_ name: String) throws -> String {
        guard case .text(let value)? = values[name] else { throw MacBrainDatabaseError.sqlite("Missing text value \(name).") }
        return value
    }

    func integer(_ name: String) throws -> Int {
        switch values[name] { case .integer(let value): return value; case .double(let value): return Int(value); default: throw MacBrainDatabaseError.sqlite("Missing integer value \(name).") }
    }

    func double(_ name: String) throws -> Double {
        switch values[name] { case .double(let value): return value; case .integer(let value): return Double(value); default: throw MacBrainDatabaseError.sqlite("Missing number value \(name).") }
    }

    func data(_ name: String) throws -> Data {
        guard case .blob(let value)? = values[name] else { throw MacBrainDatabaseError.sqlite("Missing binary value \(name).") }
        return value
    }

    func uuid(_ name: String) throws -> UUID {
        guard let value = UUID(uuidString: try text(name)) else { throw MacBrainDatabaseError.sqlite("Invalid UUID value \(name).") }
        return value
    }

    func date(_ name: String) throws -> Date { Date(timeIntervalSince1970: try double(name)) }

    func optionalInteger(_ name: String) -> Int? { try? integer(name) }

    func optionalDate(_ name: String) -> Date? {
        guard let value = values[name] else { return nil }
        switch value {
        case .double(let seconds): return Date(timeIntervalSince1970: seconds)
        case .integer(let seconds): return Date(timeIntervalSince1970: Double(seconds))
        default: return nil
        }
    }

    func stringDictionary(_ name: String) -> [String: String] {
        guard let data = try? data(name) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}

private extension ConnectorIndexHealth {
    var bindings: [SQLiteValue] {
        [
            .text(sourceID.uuidString),
            .integer(documentCount),
            .integer(chunkCount),
            .text(contentRevision),
            .integer(initialSyncCompleted ? 1 : 0),
            lastSuccessfulSync.map { .double($0.timeIntervalSince1970) } ?? .null,
            lastVerifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            lastError.map(SQLiteValue.text) ?? .null,
        ]
    }

    init(row: SQLiteRow) throws {
        let lastError: String?
        if case .text(let value)? = row.values["last_error"] {
            lastError = value
        } else {
            lastError = nil
        }
        self.init(
            sourceID: try row.uuid("source_id"),
            documentCount: try row.integer("document_count"),
            chunkCount: try row.integer("chunk_count"),
            contentRevision: try row.text("content_revision"),
            initialSyncCompleted: try row.integer("initial_sync_completed") != 0,
            lastSuccessfulSync: row.optionalDate("last_successful_sync"),
            lastVerifiedAt: row.optionalDate("last_verified_at"),
            lastError: lastError
        )
    }
}

private extension StoredDocument {
    var bindings: [SQLiteValue] {
        [.text(id.uuidString), .text(sourceID.uuidString), .text(externalID), .text(title), .text(text), .text(sourceLabel), .text(contentHash), createdAt.map { .double($0.timeIntervalSince1970) } ?? .null, modifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null, .integer(isDeleted ? 1 : 0), .blob((try? JSONEncoder().encode(metadata)) ?? Data())]
    }

    /// A typed operation's candidate row: no text, and the stored content
    /// hash instead of a new one, since tens of thousands are read at once.
    init(candidateRow row: SQLiteRow, decoder: JSONDecoder) throws {
        id = try row.uuid("id")
        sourceID = try row.uuid("source_id")
        externalID = try row.text("external_id")
        title = try row.text("title")
        text = ""
        sourceLabel = try row.text("source_label")
        contentHash = try row.text("content_hash")
        createdAt = row.values["created_at"].flatMap { if case .double(let value) = $0 { Date(timeIntervalSince1970: value) } else { nil } }
        modifiedAt = row.values["modified_at"].flatMap { if case .double(let value) = $0 { Date(timeIntervalSince1970: value) } else { nil } }
        isDeleted = try row.integer("is_deleted") != 0
        metadata = (try? decoder.decode([String: String].self, from: row.data("metadata"))) ?? [:]
    }

    init(row: SQLiteRow) throws {
        self.init(id: try row.uuid("id"), sourceID: try row.uuid("source_id"), externalID: try row.text("external_id"), title: try row.text("title"), text: try row.text("text"), sourceLabel: try row.text("source_label"), createdAt: row.values["created_at"].flatMap { if case .double(let value) = $0 { Date(timeIntervalSince1970: value) } else { nil } }, modifiedAt: row.values["modified_at"].flatMap { if case .double(let value) = $0 { Date(timeIntervalSince1970: value) } else { nil } }, isDeleted: try row.integer("is_deleted") != 0, metadata: (try? JSONDecoder().decode([String: String].self, from: row.data("metadata"))) ?? [:])
    }
}

private extension StoredChunk {
    var bindings: [SQLiteValue] {
        [.text(id.uuidString), .text(documentID.uuidString), .text(sourceID.uuidString), .text(text), .integer(startOffset), .integer(endOffset), pageNumber.map(SQLiteValue.integer) ?? .null, lineStart.map(SQLiteValue.integer) ?? .null, lineEnd.map(SQLiteValue.integer) ?? .null]
    }

    init(row: SQLiteRow) throws {
        self.init(id: try row.uuid("id"), documentID: try row.uuid("document_id"), sourceID: try row.uuid("source_id"), text: try row.text("text"), startOffset: try row.integer("start_offset"), endOffset: try row.integer("end_offset"), pageNumber: row.optionalInteger("page_number"), lineStart: row.optionalInteger("line_start"), lineEnd: row.optionalInteger("line_end"))
    }
}

private extension IndexingJob {
    init(row: SQLiteRow) throws {
        guard let kind = IndexingJobKind(rawValue: try row.text("kind")),
              let state = IndexingJobState(rawValue: try row.text("state")) else {
            throw MacBrainDatabaseError.sqlite("Unknown indexing job state.")
        }
        self.init(
            id: try row.uuid("id"),
            sourceID: try row.uuid("source_id"),
            kind: kind,
            state: state,
            chunkIDs: row.values["chunk_ids"].flatMap { value in
                if case .blob(let data) = value { return try? JSONDecoder().decode([UUID].self, from: data) }
                return nil
            } ?? [],
            attempts: row.optionalInteger("attempts") ?? 0,
            detail: row.values["detail"].flatMap { if case .text(let value) = $0 { value } else { nil } },
            createdAt: try row.date("created_at"),
            updatedAt: try row.date("updated_at"),
            processedChunkCount: row.optionalInteger("processed_chunk_count") ?? 0
        )
    }
}

private extension StoredConversation {
    init(row: SQLiteRow) throws {
        self.init(id: try row.uuid("id"), title: try row.text("title"), greeting: try row.text("greeting"), modelIdentifier: try row.text("model_identifier"), createdAt: try row.date("created_at"), updatedAt: try row.date("updated_at"), isArchived: try row.integer("is_archived") != 0, isPinned: try row.integer("is_pinned") != 0)
    }
}

private extension StoredMessage {
    init(row: SQLiteRow) throws {
        guard let role = StoredMessageRole(rawValue: try row.text("role")) else {
            throw MacBrainDatabaseError.sqlite("Unknown stored message role.")
        }
        let entries = (try? JSONDecoder().decode([String].self, from: row.data("grounding_source_ids"))) ?? []
        self.init(
            id: try row.uuid("id"),
            conversationID: try row.uuid("conversation_id"),
            role: role,
            text: try row.text("text"),
            createdAt: try row.date("created_at"),
            groundingSourceIDs: entries.filter { !$0.hasPrefix(Self.usedSourcePrefix) },
            groundingChunkIDs: ((try? JSONDecoder().decode([String].self, from: row.data("grounding_chunk_ids"))) ?? [])
                .compactMap(UUID.init(uuidString:)),
            usedSourceIDs: Set(entries.compactMap { entry in
                entry.hasPrefix(Self.usedSourcePrefix)
                    ? UUID(uuidString: String(entry.dropFirst(Self.usedSourcePrefix.count)))
                    : nil
            })
        )
    }

    /// Marks an entry of `messages.grounding_source_ids` that names a
    /// connected source the answer was read from. Every other entry is a
    /// citation ID (`S1`), which never holds a colon.
    static let usedSourcePrefix = "source:"

    /// What `grounding_source_ids` holds: the citation IDs, then the sources.
    var groundingEntries: [String] {
        groundingSourceIDs + usedSourceIDs.map { Self.usedSourcePrefix + $0.uuidString }.sorted()
    }
}

/// A source's connector kind and live chunk count (`MacBrainDatabase.sourceSizes`).
struct SourceSize: Equatable, Sendable {
    let kind: String
    let chunkCount: Int
}
