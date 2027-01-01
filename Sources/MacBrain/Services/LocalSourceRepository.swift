import CryptoKit
import Foundation
import os

actor LocalSourceRepository {
    private static let logger = Logger(subsystem: "com.macbrain.app", category: "connector-query")
    private struct Snapshot: Codable {
        static let currentSchemaVersion = 2

        var schemaVersion: Int
        var records: [ConnectorRecord] = []
        var documents: [ConnectorDocument] = []

        init(
            schemaVersion: Int = Self.currentSchemaVersion,
            records: [ConnectorRecord] = [],
            documents: [ConnectorDocument] = []
        ) {
            self.schemaVersion = schemaVersion
            self.records = records
            self.documents = documents
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case records
            case documents
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
            records = try container.decodeIfPresent([ConnectorRecord].self, forKey: .records) ?? []
            documents = try container.decodeIfPresent([ConnectorDocument].self, forKey: .documents) ?? []
        }
    }

    private let fileURL: URL
    private let database: MacBrainDatabase?
    private var snapshot: Snapshot
    private var hasBootstrappedDatabase = false
    private var transientIndexHealth: [UUID: ConnectorIndexHealth] = [:]
    /// A connector generation is published only after its documents, chunks,
    /// and health row commit together. Keep that verified snapshot in memory
    /// so questions never queue behind a new generation that is still writing.
    private var verifiedIndexHealthCache: [UUID: ConnectorIndexHealth] = [:]
    /// Sources found to have a vector for every live chunk, per index
    /// identifier and source revision (`hasSourcesMissingVectors`).
    private var fullyEmbeddedSources: [String: Set<UUID>] = [:]
    /// Every `source_index_state` row, searchable or not, as the database
    /// holds it. With the records in `snapshot` it is everything
    /// `currentSourceRevision()` reads, so the question path never waits on
    /// the database for it.
    private var persistedIndexHealth: [UUID: ConnectorIndexHealth] = [:]
    /// Sources whose next sync must commit through the full verified path
    /// even if a scan finds nothing changed. See `invalidateIndexFormat(for:)`.
    private var sourcesRequiringFullCommit = Set<UUID>()
    /// Batched connectors build their next generation in memory and publish it
    /// atomically only when the final batch succeeds. SQLite remains the live,
    /// queryable authority until that commit.
    private var pendingDocumentGenerations: [UUID: [String: ConnectorDocument]] = [:]
    /// Blocks late async connector work from recreating a source that was deleted
    /// while its sync was still in flight.
    private var removedRecordIDs = Set<UUID>()

    /// Asked before a question is answered whether macOS still lets each
    /// source be read.
    private let accessChecker: any SourceAccessChecking
    /// Sources macOS refused at the last check, whatever their record says.
    private var refusedSourceIDs = Set<UUID>()
    private var lastAccessCheck: ContinuousClock.Instant?

    /// The most candidates one typed operation reads from the database.
    private let structuredCandidateLimit: Int

    init(
        fileURL: URL? = nil,
        database: MacBrainDatabase? = nil,
        structuredCandidateLimit: Int = MacBrainDatabase.structuredCandidateLimit,
        accessChecker: any SourceAccessChecking = UncheckedSourceAccess()
    ) {
        self.accessChecker = accessChecker
        let defaultURL = Self.defaultFileURL()
        let resolvedURL = fileURL ?? defaultURL
        let loadedSnapshot = Self.load(from: resolvedURL)
        self.fileURL = resolvedURL
        self.structuredCandidateLimit = structuredCandidateLimit
        self.database = database ?? (fileURL == nil ? try? MacBrainDatabase() : nil)

        if loadedSnapshot.schemaVersion < 1 {
            // Versions before explicit connector consent may contain sources
            // added automatically at launch. Do not retain that indexed data.
            self.snapshot = Snapshot()
            try? Self.persist(self.snapshot, to: resolvedURL)
        } else if loadedSnapshot.schemaVersion < Snapshot.currentSchemaVersion {
            var migratedSnapshot = loadedSnapshot
            migratedSnapshot.schemaVersion = Snapshot.currentSchemaVersion
            for index in migratedSnapshot.records.indices where
                migratedSnapshot.records[index].kind == .browserProfile
                    && migratedSnapshot.records[index].configuration.browserKind == nil
            {
                migratedSnapshot.records[index].status = .paused
                migratedSnapshot.records[index].lastError = "Choose a new Browser profile source before syncing."
                migratedSnapshot.records[index].syncProgress = nil
            }
            self.snapshot = migratedSnapshot
            try? Self.persist(self.snapshot, to: resolvedURL)
        } else {
            self.snapshot = loadedSnapshot
        }
    }

    func bootstrap() async throws {
        guard let database else { return }
        try await database.migrate()

        let legacyImportIsComplete = try await database.metadata(
            "legacy_source_import_complete"
        ) == "true"
        if !legacyImportIsComplete {
            let legacyRecords = snapshot.records
            let legacyDocumentsBySource = Dictionary(
                grouping: snapshot.documents,
                by: \.connectorID
            )
            let existingDatabaseRecords = Dictionary(
                uniqueKeysWithValues: try await database.allConnectorRecords().map { ($0.id, $0) }
            )

            for legacyRecord in legacyRecords {
                let legacySourceDocuments = legacyDocumentsBySource[legacyRecord.id] ?? []
                let verifiedHealth = try await database.verifiedIndexHealth(
                    sourceID: legacyRecord.id
                )
                let legacyContentRevision = legacySourceDocuments.isEmpty
                    ? nil
                    : Self.contentRevision(for: legacySourceDocuments)
                let verifiedGenerationMatchesLegacy = existingDatabaseRecords[legacyRecord.id] != nil
                    && verifiedHealth != nil
                    && (
                        legacySourceDocuments.isEmpty
                            || (
                                verifiedHealth?.documentCount == legacySourceDocuments.count
                                    && verifiedHealth?.contentRevision == legacyContentRevision
                            )
                    )

                if !verifiedGenerationMatchesLegacy {
                    // A partially completed migration may already have source
                    // documents in SQLite but no verified health row. Hydrate
                    // only that one source when it actually needs repair.
                    let importDocuments = if legacySourceDocuments.isEmpty,
                                             existingDatabaseRecords[legacyRecord.id] != nil {
                        try await database.documents(sourceID: legacyRecord.id)
                            .map(ConnectorDocument.init)
                    } else {
                        legacySourceDocuments
                    }
                    let hasCompletedInitialSync = legacyRecord.configuration.initialSyncCompleted
                        || legacyRecord.status == .ready
                        || legacyRecord.lastSuccessfulSync != nil
                    let health = ConnectorIndexHealth(
                        sourceID: legacyRecord.id,
                        documentCount: importDocuments.count,
                        chunkCount: 0,
                        contentRevision: Self.contentRevision(for: importDocuments),
                        initialSyncCompleted: hasCompletedInitialSync,
                        lastSuccessfulSync: legacyRecord.lastSuccessfulSync,
                        lastVerifiedAt: hasCompletedInitialSync ? .now : nil,
                        lastError: legacyRecord.lastError
                    )
                    _ = try await database.commitSourceGeneration(
                        record: legacyRecord,
                        documents: importDocuments.map(StoredDocument.init),
                        health: health
                    )
                } else {
                    var persistedRecord = legacyRecord
                    persistedRecord.documentCount = verifiedHealth?.documentCount
                        ?? legacySourceDocuments.count
                    try await database.save(connectorRecord: persistedRecord)
                }
            }
        }

        try await removeDuplicateBrowserProfiles(from: database)
        // Credential files an earlier version indexed. Every launch, so a
        // paused source, which never syncs, is cleaned too.
        try await database.removeCredentialDocuments()

        let hydratedRecords = try await database.allConnectorRecords()
        // SQLite is the document authority after migration. Keeping only the
        // small connector records here prevents every launch from decoding the
        // entire local corpus before recovery and query services can start.
        snapshot = Snapshot(records: hydratedRecords, documents: [])
        // `source_index_state` is written in the same transaction as its
        // documents and chunks. Reading those committed rows is sufficient at
        // launch; re-counting every source here can otherwise block the first
        // question behind a large connector refresh.
        persistedIndexHealth = try await database.allIndexHealth()
        verifiedIndexHealthCache = persistedIndexHealth.filter {
            $0.value.isSearchable
        }

        // This marker is intentionally last: a partially imported source set
        // is retried idempotently on the next launch.
        if !legacyImportIsComplete {
            try await database.setMetadata("legacy_source_import_complete", value: "true")
        }
        hasBootstrappedDatabase = true
    }

    private func removeDuplicateBrowserProfiles(from database: MacBrainDatabase) async throws {
        let records = try await database.allConnectorRecords()
        let healthBySourceID = try await database.allIndexHealth()
        var recordsByProfile: [String: [ConnectorRecord]] = [:]

        for record in records where record.kind == .browserProfile {
            guard let browserKind = record.configuration.browserKind,
                  let localPath = record.configuration.localPath,
                  !localPath.isEmpty else {
                continue
            }
            let standardizedPath = URL(fileURLWithPath: localPath).standardizedFileURL.path
            let key = browserKind.rawValue + "\u{1F}" + standardizedPath
            recordsByProfile[key, default: []].append(record)
        }

        for duplicates in recordsByProfile.values where duplicates.count > 1 {
            let ranked = duplicates.sorted { lhs, rhs in
                let lhsVerified = healthBySourceID[lhs.id]?.isSearchable == true
                let rhsVerified = healthBySourceID[rhs.id]?.isSearchable == true
                if lhsVerified != rhsVerified { return lhsVerified }

                let lhsDate = healthBySourceID[lhs.id]?.lastVerifiedAt
                    ?? lhs.lastSuccessfulSync
                    ?? .distantPast
                let rhsDate = healthBySourceID[rhs.id]?.lastVerifiedAt
                    ?? rhs.lastSuccessfulSync
                    ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            for duplicate in ranked.dropFirst() {
                try await database.remove(sourceID: duplicate.id)
            }
        }
    }

    func indexHealth(for connectorID: UUID) async -> ConnectorIndexHealth? {
        guard let database else { return transientIndexHealth[connectorID] }
        if let cached = verifiedIndexHealthCache[connectorID] { return cached }
        return try? await database.indexHealth(sourceID: connectorID)
    }

    func verifiedIndexHealth(for connectorID: UUID) async -> ConnectorIndexHealth? {
        guard let database else {
            return transientIndexHealth[connectorID]?.isSearchable == true
                ? transientIndexHealth[connectorID]
                : nil
        }
        if let cached = verifiedIndexHealthCache[connectorID] { return cached }
        return try? await database.verifiedIndexHealth(sourceID: connectorID)
    }

    func sourceHealth() async -> [UUID: ConnectorIndexHealth] {
        guard database != nil else { return transientIndexHealth }
        return verifiedIndexHealthCache
    }

    /// Verified source health with each source's embedding coverage (counts
    /// only) for the vectors `embeddingModel` currently produces.
    func sourceHealth(embeddingModel: String?) async -> [UUID: ConnectorIndexHealth] {
        var health = await sourceHealth()
        guard let database, let embeddingModel, !embeddingModel.isEmpty,
              let coverage = try? await database.embeddingCoverage(
                  indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel)
              ) else {
            return health
        }
        for sourceID in health.keys {
            health[sourceID]?.embeddingCoverage = coverage[sourceID]
                ?? EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 0)
        }
        return health
    }

    /// `timeZone` decides which day is "today" for `.nextEvent`.
    func executeConnectorQuery(
        _ operation: ConnectorQueryOperation,
        scope: Set<SourceConnectorKind>?,
        now: Date,
        timeZone: TimeZone = .current
    ) async -> ConnectorQueryExecution {
        await executeConnectorQuery(operation, scope: scope, now: now, timeZone: timeZone, retriesRemaining: 1)
    }

    /// The sources a question may read, or why there are none. Shared by
    /// every structured path (`executeConnectorQuery`, `structuredDocuments`).
    private enum SourceEligibility {
        case eligible([ConnectorRecord], health: [UUID: ConnectorIndexHealth])
        case notConnected(requestedKinds: Set<SourceConnectorKind>)
        case permissionNeeded(sourceKinds: Set<SourceConnectorKind>)
        case paused(sourceKinds: Set<SourceConnectorKind>)
        case indexUnavailable(sourceKinds: Set<SourceConnectorKind>)
    }

    /// Sources of the `kinds` (any kind when nil) that are not removed, are
    /// authorised and have a verified, searchable index.
    private func eligibleSources(kinds: Set<SourceConnectorKind>?) async -> SourceEligibility {
        let matchingRecords = snapshot.records.filter { record in
            !removedRecordIDs.contains(record.id) && (kinds == nil || kinds?.contains(record.kind) == true)
        }
        guard !matchingRecords.isEmpty else {
            return .notConnected(requestedKinds: kinds ?? [])
        }
        let authorizedRecords = matchingRecords.filter(mayUse)
        guard !authorizedRecords.isEmpty else {
            let kinds = Set(matchingRecords.map(\.kind))
            return matchingRecords.allSatisfy { $0.status == .paused }
                ? .paused(sourceKinds: kinds)
                : .permissionNeeded(sourceKinds: kinds)
        }
        let verifiedHealth = await sourceHealth()
        let eligibleRecords = authorizedRecords.filter { verifiedHealth[$0.id]?.isSearchable == true }
        guard !eligibleRecords.isEmpty else {
            return .indexUnavailable(sourceKinds: Set(authorizedRecords.map(\.kind)))
        }
        return .eligible(eligibleRecords, health: verifiedHealth)
    }

    /// Repository actor methods are reentrant while awaiting SQLite: true
    /// when every one of `sourceIDs` is still present and authorised, so a
    /// result read from them may be returned.
    private func stillEligible(_ sourceIDs: Set<UUID>) -> Bool {
        let current = Set(snapshot.records.compactMap { record -> UUID? in
            guard sourceIDs.contains(record.id),
                  !removedRecordIDs.contains(record.id),
                  mayUse(record) else {
                return nil
            }
            return record.id
        })
        return current == sourceIDs
    }

    private func executeConnectorQuery(
        _ operation: ConnectorQueryOperation,
        scope: Set<SourceConnectorKind>?,
        now: Date,
        timeZone: TimeZone,
        retriesRemaining: Int
    ) async -> ConnectorQueryExecution {
        let effectiveScope = Self.effectiveScope(for: operation, requestedScope: scope)
        let eligibleRecords: [ConnectorRecord]
        let verifiedHealth: [UUID: ConnectorIndexHealth]
        switch await eligibleSources(kinds: effectiveScope) {
        case .notConnected(let kinds): return .notConnected(requestedKinds: kinds)
        case .permissionNeeded(let kinds): return .permissionNeeded(sourceKinds: kinds)
        case .paused(let kinds): return .paused(sourceKinds: kinds)
        case .indexUnavailable(let kinds): return .indexUnavailable(sourceKinds: kinds)
        case .eligible(let records, let health): (eligibleRecords, verifiedHealth) = (records, health)
        }

        let eligibleIDs = Set(eligibleRecords.map(\.id))
        let eligibleKinds = Set(eligibleRecords.map(\.kind))
        let result: ConnectorQueryResult
        do {
            if operation == .count {
                result = ConnectorQueryResult(
                    operation: operation,
                    totalCount: eligibleIDs.reduce(into: 0) { total, sourceID in
                        total += verifiedHealth[sourceID]?.documentCount ?? 0
                    },
                    documents: [],
                    sourceIDs: eligibleIDs,
                    capturedAt: now
                )
            } else if let database {
                result = try await Self.databaseResult(
                    operation: operation,
                    sourceIDs: eligibleIDs,
                    now: now,
                    timeZone: timeZone,
                    database: database
                )
            } else {
                result = Self.inMemoryResult(
                    operation: operation,
                    sourceIDs: eligibleIDs,
                    documents: snapshot.documents,
                    now: now,
                    timeZone: timeZone
                )
            }
        } catch {
            return .failed(error.localizedDescription)
        }

        // If a source is removed or loses authorization during the query,
        // discard that result and resolve the operation once more.
        guard stillEligible(eligibleIDs) else {
            guard retriesRemaining > 0 else {
                let currentKinds = Set(snapshot.records.compactMap { record in
                    effectiveScope == nil || effectiveScope?.contains(record.kind) == true
                        ? record.kind
                        : nil
                })
                return currentKinds.isEmpty
                    ? .notConnected(requestedKinds: effectiveScope ?? [])
                    : .indexUnavailable(sourceKinds: currentKinds)
            }
            return await executeConnectorQuery(
                operation,
                scope: scope,
                now: now,
                timeZone: timeZone,
                retriesRemaining: retriesRemaining - 1
            )
        }

        return .result(result, sourceKinds: eligibleKinds)
    }

    /// Runs one typed operation's filter over the eligible sources of
    /// `kind`: authorised, with a verified index, not removed, and inside
    /// `scope` when the question named sources (a scope without `kind` finds
    /// nothing to query). The same eligibility as every other question path.
    func structuredDocuments(
        kind: SourceConnectorKind,
        scope: Set<SourceConnectorKind>?,
        filter: StructuredDocumentFilter,
        limit: Int,
        now: Date
    ) async -> StructuredQueryExecution<ConnectorDocument> {
        await structuredDocuments(
            kind: kind, scope: scope, filter: filter, limit: limit, now: now, retriesRemaining: 1
        )
    }

    private func structuredDocuments(
        kind: SourceConnectorKind,
        scope: Set<SourceConnectorKind>?,
        filter: StructuredDocumentFilter,
        limit: Int,
        now: Date,
        retriesRemaining: Int
    ) async -> StructuredQueryExecution<ConnectorDocument> {
        let effectiveScope = scope.map { $0.intersection([kind]) } ?? [kind]
        let eligibleRecords: [ConnectorRecord]
        let verifiedHealth: [UUID: ConnectorIndexHealth]
        switch await eligibleSources(kinds: effectiveScope) {
        case .notConnected(let kinds): return .notConnected(requestedKinds: kinds)
        case .permissionNeeded(let kinds): return .permissionNeeded(sourceKinds: kinds)
        case .paused(let kinds): return .paused(sourceKinds: kinds)
        case .indexUnavailable(let kinds): return .indexUnavailable(sourceKinds: kinds)
        case .eligible(let records, let health): (eligibleRecords, verifiedHealth) = (records, health)
        }
        let eligibleIDs = Set(eligibleRecords.map(\.id))
        let boundedLimit = min(max(limit, 1), StructuredQueryLimits.maximumItems)

        let result: StructuredQueryResult<ConnectorDocument>
        do {
            // One list of candidates, read without text, gives both the count
            // and the items; names and "written by me" are metadata.
            let matches: [ConnectorDocument]
            let items: [ConnectorDocument]
            let totalMessages: Int?
            var reachedLimit = false
            if let database {
                let candidates = try await database.structuredCandidates(
                    sourceIDs: eligibleIDs, matching: filter, limit: structuredCandidateLimit
                )
                reachedLimit = candidates.reachedLimit
                matches = filter.refine(candidates.documents.map {
                    ConnectorDocument(candidate: $0, contentHash: $0.contentHash)
                })
                let shown = Array(matches.prefix(boundedLimit))
                items = try await database.documents(ids: shown.map(\.id)).map(ConnectorDocument.init)
                // The user's own messages are counted in SQL, over the
                // matching conversations only.
                totalMessages = filter.sumsMessagesByMe
                    ? try await database.messagesWrittenByMe(ids: matches.map(\.id))
                    : filter.total(of: matches)
            } else {
                let eligible = snapshot.documents.filter { eligibleIDs.contains($0.connectorID) }
                let externalIDs = Dictionary(grouping: eligible, by: \.connectorID)
                    .mapValues { Set($0.map(\.externalID)) }
                matches = filter.refine(filter.sorted(eligible.filter { document in
                    filter.matches(document, externalIDs: externalIDs[document.connectorID] ?? [])
                }))
                items = Array(matches.prefix(boundedLimit))
                totalMessages = filter.total(of: matches)
            }
            var coverage = try await coverage(
                kind: kind, records: eligibleRecords, health: verifiedHealth, now: now
            )
            if reachedLimit {
                // Counts only: never a name, a title or a date.
                Self.logger.notice(
                    "structured_candidates_capped kind=\(kind.rawValue, privacy: .public) limit=\(self.structuredCandidateLimit, privacy: .public)"
                )
                coverage.candidateLimitReached = structuredCandidateLimit
            }
            result = StructuredQueryResult(
                items: items,
                totalCount: matches.count,
                totalMessages: totalMessages,
                capturedAt: now,
                coverage: coverage,
                breakdown: filter.breakdown(of: matches),
                sourceIDs: eligibleIDs
            )
        } catch {
            return .failed(error.localizedDescription)
        }

        guard stillEligible(eligibleIDs) else {
            guard retriesRemaining > 0 else {
                return .indexUnavailable(sourceKinds: effectiveScope)
            }
            return await structuredDocuments(
                kind: kind, scope: scope, filter: filter, limit: limit, now: now,
                retriesRemaining: retriesRemaining - 1
            )
        }
        return .result(result, sourceKinds: Set(eligibleRecords.map(\.kind)))
    }

    /// What the index of `kind` can be trusted to hold, so an empty or
    /// counted answer never claims more.
    ///
    /// - Calendar is synced for `CalendarSyncWindow` around each sync, and a
    ///   repeating event only has a document per occurrence near that sync.
    /// - Mail keeps its newest `messageLimit` messages; once it holds that
    ///   many, older mail is not indexed.
    /// - A source with a sync under way may not hold everything yet.
    private func coverage(
        kind: SourceConnectorKind,
        records: [ConnectorRecord],
        health: [UUID: ConnectorIndexHealth],
        now: Date
    ) async throws -> StructuredCoverage {
        var coverage = StructuredCoverage()
        coverage.mayBeIncomplete = records.contains { $0.status == .syncing }
        coverage.lastSync = records.compactMap { $0.lastSuccessfulSync ?? health[$0.id]?.lastSuccessfulSync }.min()
        switch kind {
        case .calendar:
            let window = CalendarSyncWindow()
            // The window moves with every sync: only what every source's
            // last sync covered is known.
            let anchors = records.map { $0.lastSuccessfulSync ?? health[$0.id]?.lastSuccessfulSync ?? now }
            let calendar = Calendar.current
            let spans = anchors.compactMap { anchor -> DateInterval? in
                let slices = window.slices(around: anchor, calendar: calendar)
                guard let first = slices.first, let last = slices.last else { return nil }
                return DateInterval(start: first.start, end: last.end)
            }
            if let start = spans.map(\.start).max(), let end = spans.map(\.end).min(), start < end {
                coverage.indexed = DateInterval(start: start, end: end)
            }
            let details = anchors.map { window.recurringDetailRange(around: $0, calendar: calendar) }
            if let start = details.map(\.lowerBound).max(), let end = details.map(\.upperBound).min(), start < end {
                coverage.recurringDetail = DateInterval(start: start, end: end)
            }
        case .appleMail:
            let limit = AppleMailLocalStoreConnector.Options().messageLimit
            let atCap = records.contains { (health[$0.id]?.documentCount ?? 0) >= limit }
            if atCap {
                let oldest = StructuredDocumentFilter(
                    predicates: [.instant(key: "sentDate", atOrAfter: nil, before: nil)],
                    orderKey: "sentDate", order: .oldestFirst
                )
                let first: ConnectorDocument?
                if let database {
                    first = try await database.structuredCandidates(
                        sourceIDs: Set(records.map(\.id)), matching: oldest, limit: 1
                    ).documents.first.map(ConnectorDocument.init)
                } else {
                    first = oldest.sorted(snapshot.documents.filter { document in
                        records.contains { $0.id == document.connectorID }
                            && StructuredDocumentFilter.instantValue(document.metadata["sentDate"]) != nil
                    }).first
                }
                if let start = first.flatMap({ ConnectorMetadataDate.instant($0.metadata["sentDate"]) }) {
                    coverage.indexed = DateInterval(start: start, end: .distantFuture)
                }
            }
        default:
            break
        }
        return coverage
    }

    func documents(for connectorID: UUID) async -> [ConnectorDocument] {
        (try? await sourceDocuments(for: connectorID)) ?? []
    }

    private static func effectiveScope(
        for operation: ConnectorQueryOperation,
        requestedScope: Set<SourceConnectorKind>?
    ) -> Set<SourceConnectorKind>? {
        switch operation {
        case .nextEvent:
            return requestedScope.map { $0.intersection([.calendar]) } ?? [.calendar]
        case .firstDueReminder:
            return requestedScope.map { $0.intersection([.reminders]) } ?? [.reminders]
        case .structured(let structured):
            return requestedScope.map { $0.intersection([structured.kind]) } ?? [structured.kind]
        case .count, .newest, .oldest:
            return requestedScope
        }
    }

    private static func databaseResult(
        operation: ConnectorQueryOperation,
        sourceIDs: Set<UUID>,
        now: Date,
        timeZone: TimeZone,
        database: MacBrainDatabase
    ) async throws -> ConnectorQueryResult {
        let totalCount: Int?
        let documents: [StoredDocument]
        switch operation {
        case .count:
            totalCount = try await database.documentCount(sourceIDs: sourceIDs)
            documents = []
        case .newest(let limit):
            totalCount = nil
            documents = try await database.documents(
                sourceIDs: sourceIDs,
                ascending: false,
                limit: limit
            )
        case .oldest(let limit):
            totalCount = nil
            documents = try await database.documents(
                sourceIDs: sourceIDs,
                ascending: true,
                limit: limit
            )
        case .nextEvent:
            totalCount = nil
            // `start` is an instant for every event, so the index can order
            // it. Which candidate is next depends on the user's day, which
            // `CalendarNextEvent` decides for this path and the in-memory one.
            // Today's all-day events began at or before `now`, hence the
            // earlier bound; the second query guarantees the first events
            // after `now` are present however many came before them.
            let sinceToday = try await database.documents(
                sourceIDs: sourceIDs,
                metadataDateKey: "start",
                after: CalendarNextEvent.candidateLowerBound(now: now, timeZone: timeZone),
                metadataEquals: [:],
                ascending: true,
                limit: 100
            )
            let upcoming = try await database.documents(
                sourceIDs: sourceIDs,
                metadataDateKey: "start",
                after: now,
                metadataEquals: [:],
                ascending: true,
                limit: 10
            )
            let candidates = sinceToday + upcoming.filter { document in
                !sinceToday.contains { $0.id == document.id }
            }
            let next = CalendarNextEvent.select(
                from: candidates.map(ConnectorDocument.init),
                now: now,
                timeZone: timeZone
            )
            documents = candidates.filter { $0.id == next?.id }
        case .firstDueReminder:
            totalCount = nil
            documents = try await database.documents(
                sourceIDs: sourceIDs,
                metadataDateKey: "due",
                after: nil,
                metadataEquals: ["completed": "false"],
                ascending: true,
                limit: 1
            )
        case .structured:
            // Typed operations run through `structuredDocuments(kind:…)`.
            totalCount = nil
            documents = []
        }
        return ConnectorQueryResult(
            operation: operation,
            totalCount: totalCount,
            documents: documents.map(ConnectorDocument.init),
            sourceIDs: sourceIDs,
            capturedAt: now
        )
    }

    private static func inMemoryResult(
        operation: ConnectorQueryOperation,
        sourceIDs: Set<UUID>,
        documents: [ConnectorDocument],
        now: Date,
        timeZone: TimeZone
    ) -> ConnectorQueryResult {
        let eligible = documents.filter { sourceIDs.contains($0.connectorID) }
        let totalCount: Int?
        let selected: [ConnectorDocument]
        switch operation {
        case .count:
            totalCount = eligible.count
            selected = []
        case .newest(let limit):
            totalCount = nil
            selected = Array(eligible.sorted(by: Self.newestFirst).prefix(Self.boundedLimit(limit)))
        case .oldest(let limit):
            totalCount = nil
            selected = Array(eligible.sorted(by: Self.oldestFirst).prefix(Self.boundedLimit(limit)))
        case .nextEvent:
            totalCount = nil
            selected = CalendarNextEvent.select(from: eligible, now: now, timeZone: timeZone).map { [$0] } ?? []
        case .firstDueReminder:
            totalCount = nil
            selected = Array(
                eligible
                    .compactMap { document -> (ConnectorDocument, Date)? in
                        guard document.metadata["completed"] == "false",
                              let date = Self.metadataDate(document.metadata["due"]) else {
                            return nil
                        }
                        return (document, date)
                    }
                    .sorted { $0.1 < $1.1 }
                    .prefix(1)
                    .map(\.0)
            )
        case .structured:
            // Typed operations run through `structuredDocuments(kind:…)`.
            totalCount = nil
            selected = []
        }
        return ConnectorQueryResult(
            operation: operation,
            totalCount: totalCount,
            documents: selected,
            sourceIDs: sourceIDs,
            capturedAt: now
        )
    }

    private static func boundedLimit(_ limit: Int) -> Int {
        min(max(limit, 1), 100)
    }

    private static func newestFirst(_ lhs: ConnectorDocument, _ rhs: ConnectorDocument) -> Bool {
        let left = lhs.modifiedAt ?? lhs.createdAt ?? .distantPast
        let right = rhs.modifiedAt ?? rhs.createdAt ?? .distantPast
        return left == right ? lhs.externalID < rhs.externalID : left > right
    }

    private static func oldestFirst(_ lhs: ConnectorDocument, _ rhs: ConnectorDocument) -> Bool {
        let left = lhs.modifiedAt ?? lhs.createdAt ?? .distantPast
        let right = rhs.modifiedAt ?? rhs.createdAt ?? .distantPast
        return left == right ? lhs.externalID < rhs.externalID : left < right
    }

    private static func metadataDate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        return try? Date(value, strategy: .iso8601)
    }

    func reconciledDocuments(
        for connectorID: UUID,
        changedDocuments: [ConnectorDocument],
        presentExternalIDs: [String]
    ) async throws -> [ConnectorDocument] {
        try ensureSourceHasNotBeenRemoved(connectorID)
        let existingDocuments = try await sourceDocuments(for: connectorID)
        try ensureSourceHasNotBeenRemoved(connectorID)
        let existingByExternalID = Dictionary(
            uniqueKeysWithValues: existingDocuments.map { ($0.externalID, $0) }
        )
        let changedByExternalID = Dictionary(
            uniqueKeysWithValues: changedDocuments.map { ($0.externalID, $0) }
        )
        return presentExternalIDs.compactMap { externalID in
            changedByExternalID[externalID] ?? existingByExternalID[externalID]
        }
    }

    func commitSourceGeneration(
        record: ConnectorRecord,
        documents: [ConnectorDocument]
    ) async throws -> ConnectorIndexHealth {
        try ensureSourceHasNotBeenRemoved(record.id)
        let cachedDocuments = replacementDocuments(
            for: record.id,
            incoming: documents,
            existing: database == nil
                ? snapshot.documents.filter { $0.connectorID == record.id }
                : []
        )
        let timestamp = record.lastSuccessfulSync ?? .now
        var health = ConnectorIndexHealth(
            sourceID: record.id,
            documentCount: cachedDocuments.count,
            chunkCount: cachedDocuments.count,
            contentRevision: Self.contentRevision(for: cachedDocuments),
            initialSyncCompleted: record.configuration.initialSyncCompleted,
            lastSuccessfulSync: record.lastSuccessfulSync,
            lastVerifiedAt: timestamp,
            lastError: record.lastError
        )

        if let database {
            health = try await database.commitSourceGeneration(
                record: record,
                documents: cachedDocuments.map(StoredDocument.init),
                health: health
            )
            // Actor reentrancy: deletion can run while SQLite is committing.
            // Never restore in-memory state after a concurrent remove.
            try ensureSourceHasNotBeenRemoved(record.id)
            verifiedIndexHealthCache[record.id] = health
            persistedIndexHealth[record.id] = health
        } else {
            transientIndexHealth[record.id] = health
        }
        sourcesRequiringFullCommit.remove(record.id)

        var committedRecord = keepingPause(record)
        committedRecord.documentCount = health.documentCount
        if let database, committedRecord.status != record.status {
            try await database.save(connectorRecord: committedRecord)
        }
        if let index = snapshot.records.firstIndex(where: { $0.id == record.id }) {
            snapshot.records[index] = committedRecord
        } else {
            snapshot.records.append(committedRecord)
        }
        pendingDocumentGenerations[record.id] = nil
        if database == nil {
            snapshot.documents.removeAll { $0.connectorID == record.id }
            snapshot.documents.append(contentsOf: cachedDocuments)
        }
        try persist()
        return health
    }

    func commitReconciledSourceGeneration(
        record: ConnectorRecord,
        changedDocuments: [ConnectorDocument],
        presentExternalIDs: [String]
    ) async throws -> ConnectorIndexHealth {
        try ensureSourceHasNotBeenRemoved(record.id)
        guard let database else {
            let reconciled = try await reconciledDocuments(
                for: record.id,
                changedDocuments: changedDocuments,
                presentExternalIDs: presentExternalIDs
            )
            return try await commitSourceGeneration(record: record, documents: reconciled)
        }

        let timestamp = record.lastSuccessfulSync ?? .now
        let proposedHealth = ConnectorIndexHealth(
            sourceID: record.id,
            initialSyncCompleted: record.configuration.initialSyncCompleted,
            lastSuccessfulSync: record.lastSuccessfulSync,
            lastVerifiedAt: timestamp,
            lastError: record.lastError
        )
        let health = try await database.commitReconciledSourceGeneration(
            record: record,
            changedDocuments: changedDocuments.map(StoredDocument.init),
            presentExternalIDs: presentExternalIDs,
            health: proposedHealth
        )
        // Actor reentrancy: a user can remove the source while SQLite commits.
        try ensureSourceHasNotBeenRemoved(record.id)
        verifiedIndexHealthCache[record.id] = health
        persistedIndexHealth[record.id] = health
        sourcesRequiringFullCommit.remove(record.id)

        var committedRecord = keepingPause(record)
        committedRecord.documentCount = health.documentCount
        if committedRecord.status != record.status {
            try await database.save(connectorRecord: committedRecord)
        }
        if let index = snapshot.records.firstIndex(where: { $0.id == record.id }) {
            snapshot.records[index] = committedRecord
        } else {
            snapshot.records.append(committedRecord)
        }
        pendingDocumentGenerations[record.id] = nil
        try persist()
        return health
    }

    /// Records a completed sync that found the source identical to its
    /// verified generation, without touching that generation's documents.
    ///
    /// Only the record and the health row's sync time are written, in one
    /// transaction. `lastVerifiedAt` keeps the time of the commit that
    /// verified the index.
    ///
    /// Returns nil, and writes nothing, when the caller must commit normally:
    /// the source has no verified generation in the database, its index
    /// format was invalidated, or it still holds documents split by another
    /// chunker version, which only a verified commit re-chunks.
    func confirmUnchangedSourceGeneration(record: ConnectorRecord) async throws -> ConnectorIndexHealth? {
        try ensureSourceHasNotBeenRemoved(record.id)
        guard let database,
              !sourcesRequiringFullCommit.contains(record.id),
              var health = await verifiedIndexHealth(for: record.id),
              try await database.outdatedChunkDocumentCount(sourceID: record.id) == 0 else {
            return nil
        }
        health.lastSuccessfulSync = record.lastSuccessfulSync
        health.lastError = record.lastError
        var confirmedRecord = record
        confirmedRecord.documentCount = health.documentCount
        try await database.confirmUnchangedSourceGeneration(record: confirmedRecord, health: health)
        // Actor reentrancy: a user can remove the source while SQLite writes.
        try ensureSourceHasNotBeenRemoved(record.id)
        verifiedIndexHealthCache[record.id] = health
        persistedIndexHealth[record.id] = health
        if keepingPause(confirmedRecord).status == .paused {
            confirmedRecord.status = .paused
            try await database.save(connectorRecord: confirmedRecord)
        }
        if let index = snapshot.records.firstIndex(where: { $0.id == record.id }) {
            snapshot.records[index] = confirmedRecord
        } else {
            snapshot.records.append(confirmedRecord)
        }
        try persist()
        return health
    }

    /// Whether the source holds documents split by another chunker version.
    func hasOutdatedChunks(for sourceID: UUID) async -> Bool {
        guard let database else { return false }
        return ((try? await database.outdatedChunkDocumentCount(sourceID: sourceID)) ?? 0) > 0
    }

    /// The one way to say "what is indexed for this source was built by an
    /// older index format": chunking today, embeddings or extraction later.
    ///
    /// The source's fingerprints are cleared, so its next scan reads every
    /// item again and reports all of them as changed, which is what makes the
    /// coordinator queue them for embedding and graph extraction again. Until
    /// that sync commits, the "nothing changed" shortcut is refused.
    ///
    /// The verified generation is deliberately kept: search reads its
    /// eligible sources from it, so the source keeps answering from its
    /// previous index until the new one is committed.
    ///
    /// Call it between syncs of the source, as the coordinator does.
    func invalidateIndexFormat(for sourceID: UUID) async throws {
        sourcesRequiringFullCommit.insert(sourceID)
        try await clearFileFingerprints(for: sourceID)
    }

    /// Forgets what earlier scans recorded about a source's items, so the next
    /// scan reads each of them again.
    func clearFileFingerprints(for sourceID: UUID) async throws {
        try ensureSourceHasNotBeenRemoved(sourceID)
        if let index = snapshot.records.firstIndex(where: { $0.id == sourceID }) {
            snapshot.records[index].configuration.fileFingerprints = [:]
        }
        if let database {
            try await database.clearFileFingerprints(sourceID: sourceID)
        } else {
            try persist()
        }
    }

    func allRecords() -> [ConnectorRecord] {
        snapshot.records.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func record(id: UUID) -> ConnectorRecord? {
        snapshot.records.first { $0.id == id }
    }

    func save(_ record: ConnectorRecord) async throws {
        guard !removedRecordIDs.contains(record.id) else {
            throw ConnectorError.sourceUnavailable("This source no longer exists.")
        }
        if let index = snapshot.records.firstIndex(where: { $0.id == record.id }) {
            snapshot.records[index] = record
        } else {
            snapshot.records.append(record)
        }
        // Photos and other batched connectors update their progress after every
        // page. Persisting the entire document snapshot for each `.syncing`
        // update makes an incremental sync quadratic. The database record still
        // receives every update; write the recovery snapshot at terminal states.
        if record.status != .syncing {
            try persist()
        }
        if let database {
            try await database.save(connectorRecord: record)
        }
    }

    /// Updates the progress line of a syncing source in memory only.
    ///
    /// A long scan reports progress several times a second. `save` re-encodes
    /// the whole record, including every file fingerprint, and queues behind
    /// the database, so it is the wrong tool for that. Nothing is lost by not
    /// persisting it: progress is meaningless after a relaunch.
    func updateSyncProgress(id: UUID, to progress: String?) {
        guard let index = snapshot.records.firstIndex(where: { $0.id == id }),
              snapshot.records[index].status == .syncing else {
            return
        }
        snapshot.records[index].syncProgress = progress
    }

    func replaceDocuments(for connectorID: UUID, with documents: [ConnectorDocument]) async throws -> Int {
        try ensureSourceHasNotBeenRemoved(connectorID)
        let existingDocuments = try await sourceDocuments(for: connectorID)
        try ensureSourceHasNotBeenRemoved(connectorID)
        let cachedDocuments = replacementDocuments(
            for: connectorID,
            incoming: documents,
            existing: existingDocuments
        )
        let changed = existingDocuments.count != cachedDocuments.count
            || zip(existingDocuments.sorted(by: { $0.externalID < $1.externalID }), cachedDocuments.sorted(by: { $0.externalID < $1.externalID })).contains {
                $0.externalID != $1.externalID || !$0.matchesCacheEntry(for: $1)
            }
        guard changed else {
            if let database {
                let indexIsIntact = try await database.sourceIndexIsIntact(
                    sourceID: connectorID,
                    expectedDocumentCount: cachedDocuments.count
                )
                if !indexIsIntact {
                    try await database.replaceSourceDocuments(
                        sourceID: connectorID,
                        documents: cachedDocuments.map(StoredDocument.init)
                    )
                }
            }
            return existingDocuments.count
        }

        if let database {
            try await database.replaceSourceDocuments(
                sourceID: connectorID,
                documents: cachedDocuments.map(StoredDocument.init)
            )
            try ensureSourceHasNotBeenRemoved(connectorID)
            pendingDocumentGenerations[connectorID] = nil
        } else {
            snapshot.documents.removeAll { $0.connectorID == connectorID }
            snapshot.documents.append(contentsOf: cachedDocuments)
            try persist()
        }
        return cachedDocuments.count
    }

    func changedExternalIDs(for connectorID: UUID, incoming documents: [ConnectorDocument]) async -> Set<String> {
        var seen = Set<String>()
        let unique = documents.filter { seen.insert($0.externalID + $0.contentHash).inserted }
        let existingDocuments = (try? await sourceDocuments(for: connectorID)) ?? []
        let existing = Dictionary(
            uniqueKeysWithValues: existingDocuments.map { ($0.externalID, $0) }
        )
        return Set(unique.compactMap { document in
            guard let cached = existing[document.externalID], cached.matchesCacheEntry(for: document) else {
                return document.externalID
            }
            return nil
        })
    }

    func mergeDocuments(
        for connectorID: UUID,
        with documents: [ConnectorDocument],
        updateSearchIndex: Bool = true
    ) async throws -> Int {
        try ensureSourceHasNotBeenRemoved(connectorID)
        let existingDocuments = try await sourceDocuments(for: connectorID)
        try ensureSourceHasNotBeenRemoved(connectorID)
        var documentsByExternalID: [String: ConnectorDocument] = [:]
        for document in documents {
            documentsByExternalID[document.externalID] = document
        }
        let existingByExternalID = Dictionary(
            uniqueKeysWithValues: existingDocuments.map { ($0.externalID, $0) }
        )
        let incomingIDs = Set(documentsByExternalID.keys)
        let cachedDocuments = documentsByExternalID.values.map { incoming in
            guard let existing = existingByExternalID[incoming.externalID], existing.matchesCacheEntry(for: incoming) else {
                return incoming
            }
            return existing
        }
        let changed = cachedDocuments.contains { incoming in
            guard let existing = existingByExternalID[incoming.externalID] else { return true }
            return !existing.matchesCacheEntry(for: incoming)
        }
        guard changed else { return await documentCount(for: connectorID) }
        if let database {
            if updateSearchIndex {
                try await database.upsertSourceDocuments(
                    sourceID: connectorID,
                    documents: cachedDocuments.map(StoredDocument.init)
                )
                try ensureSourceHasNotBeenRemoved(connectorID)
                return await documentCount(for: connectorID)
            }

            var pending = existingByExternalID
            for document in cachedDocuments {
                pending[document.externalID] = document
            }
            pendingDocumentGenerations[connectorID] = pending
            return pending.count
        }

        snapshot.documents.removeAll {
            $0.connectorID == connectorID && incomingIDs.contains($0.externalID)
        }
        snapshot.documents.append(contentsOf: cachedDocuments)
        try persist()
        return await documentCount(for: connectorID)
    }

    func refreshSearchIndex(for connectorID: UUID) async throws {
        try ensureSourceHasNotBeenRemoved(connectorID)
        if let database {
            let documents = try await sourceDocuments(for: connectorID)
            try ensureSourceHasNotBeenRemoved(connectorID)
            try await database.replaceSourceDocuments(
                sourceID: connectorID,
                documents: documents.map(StoredDocument.init)
            )
        }
    }

    func reconcileDocuments(
        for connectorID: UUID,
        changedDocuments: [ConnectorDocument],
        presentExternalIDs: [String]
    ) async throws -> Int {
        try ensureSourceHasNotBeenRemoved(connectorID)
        let existingDocuments = try await sourceDocuments(for: connectorID)
        try ensureSourceHasNotBeenRemoved(connectorID)
        let existingByExternalID = Dictionary(
            uniqueKeysWithValues: existingDocuments.map { ($0.externalID, $0) }
        )
        let changedByExternalID = Dictionary(
            uniqueKeysWithValues: changedDocuments.map { ($0.externalID, $0) }
        )
        let reconciled = presentExternalIDs.compactMap { externalID in
            changedByExternalID[externalID] ?? existingByExternalID[externalID]
        }
        let existing = existingDocuments
        let changed = existing.count != reconciled.count
            || zip(existing.sorted { $0.externalID < $1.externalID }, reconciled.sorted { $0.externalID < $1.externalID }).contains {
                $0.externalID != $1.externalID || !$0.matchesCacheEntry(for: $1)
            }
        guard changed else { return existing.count }

        if let database {
            try await database.replaceSourceDocuments(
                sourceID: connectorID,
                documents: reconciled.map(StoredDocument.init)
            )
            try ensureSourceHasNotBeenRemoved(connectorID)
            pendingDocumentGenerations[connectorID] = nil
        } else {
            snapshot.documents.removeAll { $0.connectorID == connectorID }
            snapshot.documents.append(contentsOf: reconciled)
            try persist()
        }
        return reconciled.count
    }

    /// Sources whose stored chunks predate the current `DocumentChunker`.
    /// Their next verified commit re-chunks them; until then they answer from
    /// the chunks they have.
    func sourceIDsWithOutdatedChunks() async -> Set<UUID> {
        guard let database else { return [] }
        return (try? await database.sourceIDsWithOutdatedChunks()) ?? []
    }

    func indexedChunkIDs(for connectorID: UUID, externalIDs: Set<String>) async -> [UUID] {
        guard let database else { return [] }
        return (try? await database.chunkIDs(sourceID: connectorID, documentExternalIDs: externalIDs)) ?? []
    }

    func remove(id: UUID) async throws {
        removedRecordIDs.insert(id)
        transientIndexHealth[id] = nil
        verifiedIndexHealthCache[id] = nil
        persistedIndexHealth[id] = nil
        sourcesRequiringFullCommit.remove(id)
        pendingDocumentGenerations[id] = nil
        snapshot.records.removeAll { $0.id == id }
        snapshot.documents.removeAll { $0.connectorID == id }
        try persist()
        if let database {
            try await database.remove(sourceID: id)
        }
    }

    func search(
        _ query: String,
        limit: Int = 5,
        sourceKinds: Set<SourceConnectorKind>? = nil
    ) async -> [ConnectorDocument] {
        let sourceIDs = await eligibleSourceIDs(sourceKinds: sourceKinds)
        guard !sourceIDs.isEmpty else { return [] }
        if let database, let documents = try? await database.searchDocuments(
            matching: query,
            limit: limit,
            sourceIDs: sourceIDs
        ) {
            return documents.map(ConnectorDocument.init)
        }

        let tokens = query
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count > 1 }
        guard !tokens.isEmpty else { return [] }

        let scoredDocuments: [(document: ConnectorDocument, score: Int)] = snapshot.documents
            .filter { sourceIDs.contains($0.connectorID) }
            .map { document in
                let haystack = [document.title, document.text, document.sourceLabel]
                    .joined(separator: " ")
                    .lowercased()
                let score = tokens.reduce(into: 0) { partialResult, token in
                    partialResult += haystack.components(separatedBy: token).count - 1
                }
                return (document: document, score: score)
            }

        return scoredDocuments
            .filter { $0.1 > 0 }
            .sorted { lhs, rhs in
                lhs.1 == rhs.1
                    ? (lhs.0.modifiedAt ?? .distantPast) > (rhs.0.modifiedAt ?? .distantPast)
                    : lhs.1 > rhs.1
            }
            .prefix(limit)
            .map(\.document)
    }

    func searchEvidence(
        _ query: String,
        using provider: any InferenceProvider,
        embeddingModel: String,
        limit: Int = PromptBudgetPolicy.standard.maximumEvidenceItems,
        sourceKinds: Set<SourceConnectorKind>? = nil,
        focusQuery: String? = nil,
        reportsCoverage: Bool = false,
        keywordMatches: KeywordMatches? = nil
    ) async -> EvidenceSearchResult {
        let sourceIDs = await eligibleSourceIDs(sourceKinds: sourceKinds)
        guard !sourceIDs.isEmpty else { return .empty }
        if let database {
            let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: embeddingModel)
            do {
                return try await HybridEvidenceRetriever(
                    database: database,
                    provider: provider,
                    embeddingModel: embeddingModel
                ).search(
                    query,
                    limit: limit,
                    sourceIDs: sourceIDs,
                    focusQuery: focusQuery,
                    reportsCoverage: reportsCoverage,
                    keywordMatches: keywordMatches,
                    missingVectors: { [self] scope in
                        try await self.hasSourcesMissingVectors(scope ?? sourceIDs, indexIdentifier: identifier)
                    }
                )
            } catch {
                // A failed search says nothing about what is indexed.
                var failed = EvidenceSearchResult.empty
                failed.semanticSearch = .failed
                failed.semanticCoverageIncomplete = true
                return failed
            }
        }

        let documents = await search(query, limit: max(limit, snapshot.documents.count))
            .filter { sourceIDs.contains($0.connectorID) }
            .prefix(limit)
        let evidence = documents.enumerated().map { index, document in
            let sourceType = record(id: document.connectorID)?.kind.rawValue ?? "local"
            let location = CitationSourceLocation.resolve(
                sourceType: sourceType,
                externalID: document.externalID,
                metadata: document.metadata
            )
            return RetrievalEvidence(
                citationID: "S\(index + 1)", chunkID: UUID(), sourceTitle: document.title,
                sourceType: sourceType,
                sourcePath: location.reference,
                sourceDate: document.modifiedAt ?? document.createdAt,
                excerpt: String(document.text.prefix(1_500)), startOffset: 0,
                endOffset: min(document.text.utf16.count, 1_500), pageNumber: nil,
                score: 1 / Double(index + 1),
                sourceURL: location.url,
                metadata: document.metadata
            ).maskingSecrets()
        }
        return EvidenceSearchResult(evidence: evidence, isLowConfidence: evidence.isEmpty)
    }

    /// Whether some source in `sourceIDs` has a live chunk without a vector
    /// for `indexIdentifier`. A source found fully embedded is remembered
    /// until the source revision changes (only new content can open a gap
    /// again); a gap is always looked up afresh, since the backfill closes it.
    func hasSourcesMissingVectors(_ sourceIDs: Set<UUID>, indexIdentifier: String) async throws -> Bool {
        guard let database else { return false }
        let key = indexIdentifier + "|" + (await currentSourceRevision())
        let known = fullyEmbeddedSources[key] ?? []
        let unknown = sourceIDs.subtracting(known)
        guard !unknown.isEmpty else { return false }
        let missing = try await database.sourceIDsMissingVectors(indexIdentifier: indexIdentifier, sourceIDs: unknown)
        fullyEmbeddedSources = [key: known.union(unknown.subtracting(missing))]
        return !missing.isEmpty
    }

    /// Returns exact lexical candidates without waiting for Ollama or querying
    /// the vector/graph indexes. Ambiguous prompts use this as a cheap,
    /// deterministic activation gate before hybrid retrieval.
    func searchLexicalEvidence(
        _ query: String,
        limit: Int = PromptBudgetPolicy.standard.maximumEvidenceItems,
        sourceKinds: Set<SourceConnectorKind>? = nil,
        focusQuery: String? = nil
    ) async -> EvidenceSearchResult {
        let sourceIDs = await eligibleSourceIDs(sourceKinds: sourceKinds)
        guard !sourceIDs.isEmpty else { return .empty }
        if let database {
            return (try? await HybridEvidenceRetriever(database: database).searchLexical(
                query,
                limit: limit,
                sourceIDs: sourceIDs,
                focusQuery: focusQuery
            )) ?? .empty
        }

        let documents = await search(query, limit: max(limit, snapshot.documents.count))
            .filter { sourceIDs.contains($0.connectorID) }
            .prefix(limit)
        let evidence = documents.enumerated().map { index, document in
            let sourceType = record(id: document.connectorID)?.kind.rawValue ?? "local"
            let location = CitationSourceLocation.resolve(
                sourceType: sourceType,
                externalID: document.externalID,
                metadata: document.metadata
            )
            return RetrievalEvidence(
                citationID: "S\(index + 1)", chunkID: UUID(), sourceTitle: document.title,
                sourceType: sourceType,
                sourcePath: location.reference,
                sourceDate: document.modifiedAt ?? document.createdAt,
                excerpt: String(document.text.prefix(1_500)), startOffset: 0,
                endOffset: min(document.text.utf16.count, 1_500), pageNumber: nil,
                score: 1 / Double(index + 1),
                sourceURL: location.url,
                metadata: document.metadata
            ).maskingSecrets()
        }
        return EvidenceSearchResult(evidence: evidence, isLowConfidence: evidence.isEmpty)
    }

    /// The index chunks a typed answer's records start with, so that a
    /// follow-up can read them as it reads a cited passage.
    func firstChunkIDs(of documents: [ConnectorDocument]) async -> [UUID] {
        guard let database, !documents.isEmpty else { return [] }
        return (try? await database.firstChunkIDs(ofDocuments: documents.map(\.id))) ?? []
    }

    /// The first chunk of each document dated inside `interval` (its
    /// connector's own date: an event's start, a mail's sent date, a
    /// conversation's day, a reminder's due date, a note's modification, a
    /// page visit, a photo), newest first, under the same eligibility and
    /// scope as search. Each kind is dated only by its own keys
    /// (`RetrievalEvidence.ownDateKeys`),
    /// and a kind dated only by edits (notes) only when
    /// `includesEditDated`.
    ///
    /// - Parameter keepsEveryKind: Keep up to `limit` of every kind, newest
    ///   first across kinds, instead of the `limit` newest overall: a
    ///   question with a topic filters them by it, and on a full index the
    ///   newest records of any week are Messages days and mail.
    /// - Parameter query: The records that hold these words, those that hold
    ///   the most of them first, instead of the newest: a question that names
    ///   a thing besides its date. The ones that hold fewer follow while there
    ///   is room: the receipt that answers "What did I pay the plumber?" may
    ///   share fewer words with it than an advert.
    func datedEvidence(
        in interval: DateInterval,
        limit: Int = PromptBudgetPolicy.standard.maximumEvidenceItems,
        sourceKinds: Set<SourceConnectorKind>? = nil,
        includesEditDated: Bool = false,
        keepsEveryKind: Bool = false,
        matching query: String? = nil
    ) async -> EvidenceSearchResult {
        guard let database else { return .empty }
        var searched = Set<UUID>()
        var chunkIDs = [UUID]()
        var words = [UUID: Int]()
        for kind in SourceConnectorKind.allCases where sourceKinds == nil || sourceKinds?.contains(kind) == true {
            let keys = RetrievalEvidence.ownDateKeys(of: kind)
            guard !keys.isEmpty,
                  includesEditDated || !RetrievalEvidence.editDatedKinds.contains(kind) else { continue }
            let sourceIDs = await eligibleSourceIDs(sourceKinds: [kind])
            guard !sourceIDs.isEmpty else { continue }
            if let query {
                // An unreadable index gives no dated records, as below.
                let ids = (try? await database.chunkIDsOfDocuments(
                    matching: query,
                    sourceIDs: sourceIDs,
                    datedIn: interval,
                    metadataDateKeys: keys,
                    endKey: kind == .calendar ? "end" : nil,
                    limit: limit
                )) ?? []
                searched.formUnion(sourceIDs)
                chunkIDs += ids.map(\.id)
                for item in ids { words[item.id] = item.words }
                continue
            }
            guard let ids = try? await database.firstChunkIDsOfDocuments(
                      sourceIDs: sourceIDs,
                      datedIn: interval,
                      metadataDateKeys: keys,
                      limit: limit
                  ) else { continue }
            searched.formUnion(sourceIDs)
            chunkIDs += ids
        }
        if query != nil {
            // Those that hold the most words first, whatever their kind.
            chunkIDs = chunkIDs.enumerated().sorted { lhs, rhs in
                let left = words[lhs.element] ?? 0, right = words[rhs.element] ?? 0
                return left != right ? left > right : lhs.offset < rhs.offset
            }.map(\.element)
            if !keepsEveryKind { chunkIDs = Array(chunkIDs.prefix(limit)) }
        }
        guard !chunkIDs.isEmpty else { return .empty }
        let retriever = HybridEvidenceRetriever(database: database)
        let result: EvidenceSearchResult
        if keepsEveryKind {
            // One lookup reads at most `candidateLimit` chunks: in batches,
            // so the kinds listed last are read too.
            var loaded = [RetrievalEvidence]()
            var start = 0
            while start < chunkIDs.count {
                let batch = Array(chunkIDs[start..<min(chunkIDs.count, start + RetrievalConfiguration.standard.candidateLimit)])
                start += batch.count
                guard let part = try? await retriever.evidence(forChunkIDs: batch, sourceIDs: searched) else { continue }
                loaded += part.evidence
            }
            result = EvidenceSearchResult(evidence: loaded, isLowConfidence: loaded.isEmpty)
        } else {
            guard let all = try? await retriever.evidence(forChunkIDs: chunkIDs, sourceIDs: searched) else { return .empty }
            result = all
        }
        // The best matches first, in the order they were found.
        if query != nil {
            return result.replacing(evidence: result.evidence.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
        }
        // Newest first across kinds, then the budget (per kind only when
        // `keepsEveryKind`).
        let sorted = result.evidence.enumerated().sorted { lhs, rhs in
            let left = lhs.element.documentDate ?? .distantPast, right = rhs.element.documentDate ?? .distantPast
            return left != right ? left > right : lhs.offset < rhs.offset
        }.map(\.element).prefix(keepsEveryKind ? chunkIDs.count : limit)
        return result.replacing(evidence: sorted.enumerated().map { index, item in item.withCitationID("S\(index + 1)") })
    }

    /// Evidence for chunks an earlier answer cited, so a follow-up can keep
    /// them next to freshly retrieved evidence. Bound by the same source
    /// eligibility and scope as search; chunks that are gone are left out.
    func citedEvidence(
        chunkIDs: [UUID],
        sourceKinds: Set<SourceConnectorKind>? = nil
    ) async -> EvidenceSearchResult {
        guard !chunkIDs.isEmpty, let database else { return .empty }
        let sourceIDs = await eligibleSourceIDs(sourceKinds: sourceKinds)
        guard !sourceIDs.isEmpty else { return .empty }
        return (try? await HybridEvidenceRetriever(database: database).evidence(
            forChunkIDs: chunkIDs,
            sourceIDs: sourceIDs
        )) ?? .empty
    }

    /// The contacts of connected Contacts sources, bound by the same
    /// eligibility as search.
    func eligibleContacts() async -> [ContactDirectory.Contact] {
        var contacts: [ContactDirectory.Contact] = []
        for sourceID in await eligibleSourceIDs(sourceKinds: [.contacts]) {
            contacts += await documents(for: sourceID).map { document in
                func values(_ key: String) -> [String] {
                    (document.metadata[key] ?? "").components(separatedBy: ", ").filter { !$0.isEmpty }
                }
                return ContactDirectory.Contact(
                    name: document.title, phones: values("phones"), emails: values("emails")
                )
            }
        }
        return contacts
    }

    func documentCount(for connectorID: UUID) async -> Int {
        if let pending = pendingDocumentGenerations[connectorID] {
            return pending.count
        }
        guard !removedRecordIDs.contains(connectorID) else { return 0 }
        if let database {
            let count = try? await database.documentCount(sourceIDs: [connectorID])
            guard !removedRecordIDs.contains(connectorID) else { return 0 }
            return count ?? 0
        }
        return snapshot.documents.filter { $0.connectorID == connectorID }.count
    }

    /// Changes whenever what a question may read changes: a source's
    /// access or status, or the content of a verified generation.
    ///
    /// Every question asks for it. Once the database is bootstrapped it is
    /// computed from state already in memory, a handful of short strings per
    /// source, so it neither grows with the size of a source nor queues behind
    /// a commit that is holding the database.
    func currentSourceRevision() async -> String {
        if database != nil, hasBootstrappedDatabase {
            return Self.sourceRevision(
                records: snapshot.records.map { record in
                    guard record.status.allowsUse, !mayUse(record) else { return record }
                    var refused = record
                    refused.status = .needsAuthorization
                    return refused
                },
                health: Array(persistedIndexHealth.values)
            )
        }
        if let database,
           let state = try? await database.sourceRevisionState() {
            return Self.sourceRevision(records: state.records, health: state.health)
        }

        let accessMaterial = snapshot.records
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { "\($0.id.uuidString)|\($0.kind.rawValue)|\($0.status.rawValue)" }
            .joined(separator: "\n")
        let documentMaterial = snapshot.documents
            .sorted { lhs, rhs in
                (lhs.connectorID.uuidString, lhs.externalID) < (rhs.connectorID.uuidString, rhs.externalID)
            }
            .map { document in
                let metadata = document.metadata
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: "&")
                let modifiedAt = document.modifiedAt?.timeIntervalSince1970.description ?? ""
                return "\(document.connectorID.uuidString)|\(document.externalID)|\(document.contentHash)|\(modifiedAt)|\(metadata)"
            }
            .joined(separator: "\n")
        let material = "access\n\(accessMaterial)\ndocuments\n\(documentMaterial)"
        return Self.revisionDigest(material)
    }

    private func eligibleSourceIDs(sourceKinds: Set<SourceConnectorKind>?) async -> Set<UUID> {
        let verifiedHealth = await sourceHealth()
        return Set(snapshot.records.lazy.filter { record in
            self.mayUse(record)
                && verifiedHealth[record.id]?.isSearchable == true
                && (sourceKinds == nil || sourceKinds?.contains(record.kind) == true)
        }.map(\.id))
    }

    /// Whether questions may read a source: not paused, permission not lost.
    private func mayUse(_ record: ConnectorRecord) -> Bool {
        record.status.allowsUse && !refusedSourceIDs.contains(record.id)
    }

    /// Asks macOS whether each source may still be read, and marks one it
    /// refuses as needing authorization. Cheap (a status call or one `open`
    /// per source) and never prompts; questions asked in quick succession
    /// share a check. It runs off this actor and is given up after
    /// `accessCheckTimeout`, so a stalled network volume cannot hold up an
    /// answer; the previous result then stands.
    func refreshSourceAccess() async {
        if let lastAccessCheck, lastAccessCheck.duration(to: .now) < .seconds(1) { return }
        lastAccessCheck = .now
        let records = snapshot.records.filter(\.status.allowsUse)
        guard !records.isEmpty else { return }
        let checker = accessChecker
        let results = AsyncStream<Set<UUID>?> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.yield(Set(records.filter(checker.isAccessRefused).map(\.id)))
                continuation.finish()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.accessCheckTimeout) {
                continuation.yield(nil)
                continuation.finish()
            }
        }
        guard let first = await results.first(where: { _ in true }), let refused = first else { return }
        refusedSourceIDs = refused
        for id in refused {
            // A running sync finds the refusal itself and records it.
            guard var record = record(id: id), record.status == .ready || record.status == .failed else { continue }
            record.status = .needsAuthorization
            record.lastError = "MacBrain no longer has permission to read this source. Allow access in System Settings › Privacy & Security, then reauthorize."
            try? await save(record)
        }
    }

    private static let accessCheckTimeout: TimeInterval = 0.5

    /// `conversation` without the exchanges whose answer rests on a source
    /// that may no longer be used: paused, permission lost, or removed.
    ///
    /// An answer is kept when every source it was read from
    /// (`ChatMessage.usedSourceIDs`) is usable and every index item it cites
    /// still belongs to a usable source. One stored without either is judged
    /// by the kinds of source it lists; one that lists records and names no
    /// source at all cannot be judged and is left out. When only the cited
    /// record changed, the question is kept and the old answer is not.
    func usableHistory(_ conversation: [ChatMessage]) async -> [ChatMessage] {
        guard conversation.contains(where: \.drawsOnSources) else { return conversation }
        let sourceIDs = await eligibleSourceIDs(sourceKinds: nil)
        let kinds = Set(snapshot.records.filter { sourceIDs.contains($0.id) }.map(\.kind.rawValue))
        let cited = Set(conversation.flatMap(\.groundingChunkIDs))
        let present: Set<UUID>? = if let database {
            (try? await database.indexItemIDs(cited, in: sourceIDs)) ?? []
        } else {
            nil
        }
        // A cited record that changed since, in a source that may still be
        // used: its old text is not sent again, but the question stays, so
        // that a follow-up searches what the record says now. An item that is
        // still indexed, only not under a usable source, is no such case.
        let indexed: Set<UUID> = if let database {
            (try? await database.indexItemIDs(cited, in: Set(snapshot.records.map(\.id)))) ?? cited
        } else {
            []
        }
        let changed = Set(conversation.filter { message in
            guard let present, !message.groundingChunkIDs.isEmpty, !present.isSuperset(of: message.groundingChunkIDs) else { return false }
            let listed = ChatCitationCard.parse(from: message.text).map(\.sourceType)
            return present.isSuperset(of: indexed.intersection(message.groundingChunkIDs))
                && !listed.isEmpty && listed.allSatisfy { kinds.contains($0) || ($0 == "local" && !kinds.isEmpty) }
        }.map(\.id))
        return conversation.map { message in
            changed.contains(message.id)
                ? ChatMessage(id: message.id, role: message.role, text: ConversationHistory.unansweredText, createdAt: message.createdAt)
                : message
        }.droppingExchanges { message in
            guard message.usedSourceIDs.isSubset(of: sourceIDs) else { return true }
            if let present, !message.groundingChunkIDs.isEmpty {
                return !present.isSuperset(of: message.groundingChunkIDs)
            }
            guard message.usedSourceIDs.isEmpty else { return false }
            if message.listsUnattributedRecords { return true }
            return !ChatCitationCard.parse(from: message.text).allSatisfy { card in
                kinds.contains(card.sourceType) || (card.sourceType == "local" && !kinds.isEmpty)
            }
        }
    }

    /// `record` as a finished sync may store it: a source paused while its
    /// sync was committing stays paused.
    private func keepingPause(_ record: ConnectorRecord) -> ConnectorRecord {
        guard record.status != .paused, self.record(id: record.id)?.status == .paused else { return record }
        var paused = record
        paused.status = .paused
        return paused
    }

    private func persist() throws {
        if database != nil, hasBootstrappedDatabase {
            return
        }
        try Self.persist(snapshot, to: fileURL)
    }

    private func ensureSourceHasNotBeenRemoved(_ connectorID: UUID) throws {
        guard !removedRecordIDs.contains(connectorID) else {
            throw ConnectorError.sourceUnavailable("This source no longer exists.")
        }
    }

    private func sourceDocuments(for connectorID: UUID) async throws -> [ConnectorDocument] {
        try ensureSourceHasNotBeenRemoved(connectorID)
        if let pending = pendingDocumentGenerations[connectorID] {
            return pending.values.sorted { $0.externalID < $1.externalID }
        }
        guard let database else {
            return snapshot.documents.filter { $0.connectorID == connectorID }
        }
        let documents = try await database.documents(sourceID: connectorID)
            .map(ConnectorDocument.init)
        // Actor reentrancy: deletion can run while SQLite is reading.
        try ensureSourceHasNotBeenRemoved(connectorID)
        return documents
    }

    private func replacementDocuments(
        for connectorID: UUID,
        incoming documents: [ConnectorDocument],
        existing existingDocuments: [ConnectorDocument]
    ) -> [ConnectorDocument] {
        var seenExternalIDs = Set<String>()
        let uniqueDocuments = documents.filter {
            seenExternalIDs.insert($0.externalID).inserted
        }
        let existingByExternalID = Dictionary(
            uniqueKeysWithValues: existingDocuments.map { ($0.externalID, $0) }
        )
        return uniqueDocuments.map { incoming in
            guard let existing = existingByExternalID[incoming.externalID],
                  existing.matchesCacheEntry(for: incoming) else {
                return incoming
            }
            return existing
        }
    }

    private static func persist(_ snapshot: Snapshot, to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder.local.encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
    }

    private static func load(from url: URL) -> Snapshot {
        guard let data = try? Data(contentsOf: url), let snapshot = try? JSONDecoder.local.decode(Snapshot.self, from: data) else {
            return Snapshot()
        }
        return snapshot
    }

    private static func defaultFileURL() -> URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacBrain", isDirectory: true)
        return directory.appendingPathComponent("local-sources.json")
    }

    private static func contentRevision(for documents: [ConnectorDocument]) -> String {
        SourceContentRevision.digest(documents.map {
            SourceContentRevisionEntry(
                externalID: $0.externalID,
                contentHash: $0.contentHash,
                createdAt: $0.createdAt,
                modifiedAt: $0.modifiedAt,
                metadata: $0.metadata
            )
        })
    }

    private static func sourceRevision(
        records: [ConnectorRecord],
        health: [ConnectorIndexHealth]
    ) -> String {
        let accessMaterial = records
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { record in
                [
                    record.id.uuidString,
                    record.kind.rawValue,
                    record.status.rawValue,
                    record.displayName,
                    record.configuration.initialSyncCompleted.description,
                ].joined(separator: "|")
            }
            .joined(separator: "\n")
        let indexMaterial = health
            .sorted { $0.sourceID.uuidString < $1.sourceID.uuidString }
            .map { health in
                [
                    health.sourceID.uuidString,
                    health.documentCount.description,
                    health.chunkCount.description,
                    health.contentRevision,
                    health.initialSyncCompleted.description,
                    health.isSearchable.description,
                ].joined(separator: "|")
            }
            .joined(separator: "\n")
        return revisionDigest(
            "access\n\(accessMaterial)\nverified-index\n\(indexMaterial)"
        )
    }

    private static func revisionDigest(_ material: String) -> String {
        SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private extension JSONEncoder {
    static var local: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var local: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension StoredDocument {
    init(_ document: ConnectorDocument) {
        self.init(
            id: document.id,
            sourceID: document.connectorID,
            externalID: document.externalID,
            title: document.title,
            text: document.text,
            sourceLabel: document.sourceLabel,
            createdAt: document.createdAt,
            modifiedAt: document.modifiedAt,
            metadata: document.metadata
        )
    }
}

private extension ConnectorDocument {
    /// A typed operation's candidate, read without its text: it keeps the
    /// stored content hash rather than hashing again, which over tens of
    /// thousands of candidates costs more than the read.
    init(candidate document: StoredDocument, contentHash: String) {
        id = document.id
        connectorID = document.sourceID
        externalID = document.externalID
        title = document.title
        text = document.text
        sourceLabel = document.sourceLabel
        createdAt = document.createdAt
        modifiedAt = document.modifiedAt
        metadata = document.metadata
        self.contentHash = contentHash
    }

    init(_ document: StoredDocument) {
        self.init(
            id: document.id,
            connectorID: document.sourceID,
            externalID: document.externalID,
            title: document.title,
            text: document.text,
            sourceLabel: document.sourceLabel,
            createdAt: document.createdAt,
            modifiedAt: document.modifiedAt,
            metadata: document.metadata
        )
    }
}

private extension ConnectorDocument {
    func matchesCacheEntry(for incoming: ConnectorDocument) -> Bool {
        contentHash == incoming.contentHash
            && modifiedAt == incoming.modifiedAt
            && metadata == incoming.metadata
    }
}
