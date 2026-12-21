import Foundation
import os

actor LocalSourceCoordinator {
    private let logger = Logger(subsystem: "com.macbrain.app", category: "connectors")
    private let repository: LocalSourceRepository
    private let connectors: [SourceConnectorKind: any SourceConnector]
    private let indexingJobs: IndexingJobCoordinator?
    /// How long a sync may go without reporting progress before it is failed.
    private let syncTimeout: Duration
    /// Hard ceiling on one sync's scan, however steadily it reports progress.
    private let maximumSyncDuration: Duration
    private var activeSyncIDs = Set<UUID>()
    private var activeSyncWaiters: [
        UUID: [UUID: CheckedContinuation<Result<ConnectorRecord, Error>, Never>]
    ] = [:]

    init(
        repository: LocalSourceRepository,
        indexingJobs: IndexingJobCoordinator? = nil,
        syncTimeout: Duration = .seconds(120),
        maximumSyncDuration: Duration = .seconds(7_200),
        connectors: [any SourceConnector] = [
            AppleNotesConnector(),
            AppleMailLocalStoreConnector(),
            CalendarConnector(),
            RemindersConnector(),
            ContactsConnector(),
            BrowserProfileConnector(),
            MessagesConnector(),
            PhotosMetadataConnector(),
            BooksConnector(),
            FolderConnector(),
            GitRepositoryConnector()
        ]
    ) {
        self.repository = repository
        self.indexingJobs = indexingJobs
        self.syncTimeout = syncTimeout
        self.maximumSyncDuration = maximumSyncDuration
        self.connectors = Dictionary(uniqueKeysWithValues: connectors.map { ($0.kind, $0) })
    }

    func records() async -> [ConnectorRecord] {
        await repository.allRecords()
    }

    func recoverInterruptedSyncs() async {
        let now = Date.now
        let recordsToRecover = await repository.allRecords().filter { record in
            record.status == .syncing
                || record.status == .ready
                || record.status == .failed
        }
        var sourceIDsToSync: [UUID] = []
        for var record in recordsToRecover {
            if isLegacyAutomationAuthorizationFailure(record) {
                record.status = .needsAuthorization
                record.lastError = "NotchBrain needs Automation permission to read this source. Open System Settings and allow access, then reauthorize."
                try? await repository.save(record)
                continue
            }

            // A persisted batch offset can point past pages that existed only
            // in the previous process's in-memory staging area. Always rebuild
            // an interrupted batched generation from page zero after relaunch.
            let isBatchedConnector = connectors[record.kind] is any BatchedSourceConnector

            // A failed source is retried at launch rather than left for the
            // first scheduled refresh, unless it is still backing off.
            if record.status == .failed {
                guard SyncRetryBackoff.allowsAutomaticRetry(of: record, at: now) else { continue }
                if isBatchedConnector, record.configuration.syncOffset != nil {
                    record.configuration.syncOffset = nil
                    record.syncProgress = nil
                    try? await repository.save(record)
                }
                sourceIDsToSync.append(record.id)
                continue
            }

            if record.status == .syncing, isBatchedConnector {
                record.configuration.syncOffset = nil
                record.syncProgress = nil
                try? await repository.save(record)
                sourceIDsToSync.append(record.id)
                continue
            }

            if let verifiedHealth = await repository.verifiedIndexHealth(for: record.id) {
                guard record.status == .syncing else { continue }
                record.status = .ready
                record.syncProgress = nil
                record.documentCount = verifiedHealth.documentCount
                record.lastSuccessfulSync = verifiedHealth.lastSuccessfulSync
                record.lastError = nil
                try? await repository.save(record)
                continue
            }

            // Older builds could persist `.ready` and a last-success timestamp
            // without committing source_index_state. That record is connected
            // but cannot be queried. Rescan it immediately on startup instead
            // of waiting for the normal refresh interval or claiming readiness.
            record.status = .syncing
            record.syncProgress = nil
            if isBatchedConnector {
                record.configuration.syncOffset = nil
            }
            try? await repository.save(record)
            sourceIDsToSync.append(record.id)
        }

        await withTaskGroup(of: Void.self) { group in
            var pendingIDs = sourceIDsToSync.makeIterator()
            for _ in 0..<min(3, sourceIDsToSync.count) {
                guard let sourceID = pendingIDs.next() else { break }
                group.addTask { [self] in
                    _ = try? await sync(id: sourceID)
                }
            }
            while await group.next() != nil {
                guard let sourceID = pendingIDs.next() else { continue }
                group.addTask { [self] in
                    _ = try? await sync(id: sourceID)
                }
            }
        }
    }

    private func isLegacyAutomationAuthorizationFailure(_ record: ConnectorRecord) -> Bool {
        record.kind == .appleMail
            && record.status == .failed
            && (
                record.lastError == "macOS Automation request failed."
                    || record.lastError?.localizedCaseInsensitiveContains("AppleEvent timed out") == true
            )
    }

    /// Returns when failed embedding work becomes eligible again, if any is waiting.
    @discardableResult
    func processQueuedIndexing(using provider: any InferenceProvider, embeddingModel: String) async -> Date? {
        await indexingJobs?.processPending(using: provider, embeddingModel: embeddingModel)
    }

    /// Chunks embedded per source since launch; counters, no database query.
    func indexingEmbeddedChunkCounts() async -> [UUID: Int] {
        await indexingJobs?.embeddedChunkCounts() ?? [:]
    }

    func cancelQueuedIndexing() async {
        await indexingJobs?.cancelProcessing()
    }

    func create(kind: SourceConnectorKind, displayName: String, configuration: SourceConnectorConfiguration) async throws -> ConnectorRecord {
        if !kind.supportsMultipleConnections,
           let existing = await repository.allRecords().first(where: { $0.kind == kind }) {
            return existing
        }
        let record = ConnectorRecord(kind: kind, displayName: displayName, configuration: configuration)
        try await repository.save(record)
        return record
    }

    func sync(id: UUID) async throws -> ConnectorRecord {
        if activeSyncIDs.contains(id) {
            return try await waitForActiveSync(id: id)
        }
        activeSyncIDs.insert(id)

        do {
            let record = try await performSync(id: id)
            finishActiveSync(id: id, result: .success(record))
            return record
        } catch {
            finishActiveSync(id: id, result: .failure(error))
            throw error
        }
    }

    private func performSync(id: UUID) async throws -> ConnectorRecord {
        guard var record = await repository.record(id: id) else {
            throw ConnectorError.sourceUnavailable("This source no longer exists.")
        }
        let priorVerifiedHealth = await repository.verifiedIndexHealth(for: id)
        guard record.status != .paused else { return record }
        guard let connector = connectors[record.kind] else {
            throw ConnectorError.failed("This connector is unavailable.")
        }

        record.status = .syncing
        record.lastError = nil
        try await repository.save(record)
        logger.info("Connector sync started: \(record.kind.rawValue, privacy: .public)")

        let heartbeat = SyncHeartbeat()
        let deadline = ContinuousClock.now.advanced(by: maximumSyncDuration)

        // `record` is what the failure paths below persist. A successful scan
        // is applied to a copy, so a commit that then fails cannot leave the
        // new file fingerprints or a success timestamp on a source whose
        // documents never reached the index.
        do {
            if let batchedConnector = connector as? any BatchedSourceConnector {
                return try await syncBatches(
                    using: batchedConnector,
                    record: record,
                    heartbeat: heartbeat,
                    deadline: deadline
                )
            }

            if let fileBackedConnector = connector as? any FileBackedSourceConnector {
                let outcome = try await scanAndCommit(
                    using: fileBackedConnector,
                    record: record,
                    priorVerifiedHealth: priorVerifiedHealth,
                    heartbeat: heartbeat,
                    deadline: deadline
                )
                // The scanned documents went out of scope with `scanAndCommit`.
                // Resolving chunk IDs loads a row per chunk of the source, and
                // must not be stacked on top of every scanned file's text.
                if !outcome.changedExternalIDs.isEmpty {
                    let changedChunkIDs = await repository.indexedChunkIDs(
                        for: id,
                        externalIDs: outcome.changedExternalIDs
                    )
                    await indexingJobs?.enqueue(sourceID: id, changedChunkIDs: changedChunkIDs)
                }
                return outcome.record
            }

            // Apple framework and local-library connectors may enumerate thousands
            // of records synchronously. Persist their result on this actor, but do
            // the scan itself on an independent task.
            let worker = connector
            let syncRecord = record
            let documents = try await watched(heartbeat: heartbeat, deadline: deadline) {
                try await Self.syncInWorker(worker, record: syncRecord)
            }
            if let latest = await repository.record(id: id), latest.status == .paused {
                return latest
            }
            let changedExternalIDs = await repository.changedExternalIDs(for: id, incoming: documents)
            var committed = record
            committed.configuration.initialSyncCompleted = true
            Self.markSucceeded(&committed, at: .now)
            let health = try await repository.commitSourceGeneration(
                record: committed,
                documents: documents
            )
            let changedChunkIDs = await repository.indexedChunkIDs(for: id, externalIDs: changedExternalIDs)
            await indexingJobs?.enqueue(sourceID: id, changedChunkIDs: changedChunkIDs)
            committed.documentCount = health.documentCount
            logger.info("Connector sync saved: \(record.kind.rawValue, privacy: .public), count \(health.documentCount, privacy: .public)")
            return committed
        } catch is CancellationError {
            record.status = priorVerifiedHealth == nil ? .syncing : .ready
            record.documentCount = priorVerifiedHealth?.documentCount ?? record.documentCount
            record.lastSuccessfulSync = priorVerifiedHealth?.lastSuccessfulSync
            record.syncProgress = nil
            try? await repository.save(record)
            throw CancellationError()
        } catch let error as ConnectorError {
            if error.isAuthorizationFailure {
                record.status = .needsAuthorization
            } else {
                Self.markFailed(&record, at: .now)
            }
            record.lastError = error.localizedDescription
            record.syncProgress = nil
            try? await repository.save(record)
            logger.notice("Connector authorization or source failure: \(record.kind.rawValue, privacy: .public)")
            throw error
        } catch {
            let details = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let reflected = String(reflecting: error).trimmingCharacters(in: .whitespacesAndNewlines)
            let message: String
            if details.isEmpty || details == "The operation couldn’t be completed." {
                message = reflected.isEmpty ? "The source could not be synced." : reflected
            } else {
                message = details
            }
            Self.markFailed(&record, at: .now)
            record.lastError = message
            record.syncProgress = nil
            try? await repository.save(record)
            logger.error("Connector sync failed: \(record.kind.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
            throw ConnectorError.failed(message)
        }
    }

    private struct FileBackedSyncOutcome {
        let record: ConnectorRecord
        let changedExternalIDs: Set<String>
    }

    private func scanAndCommit(
        using connector: any FileBackedSourceConnector,
        record: ConnectorRecord,
        priorVerifiedHealth: ConnectorIndexHealth?,
        heartbeat: SyncHeartbeat,
        deadline: ContinuousClock.Instant
    ) async throws -> FileBackedSyncOutcome {
        // File-backed connectors establish security-scoped access as part
        // of scanning. Their async protocol boundary yields this actor while
        // preserving that access in the originating task context.
        let id = record.id
        let scanStartedAt = Date.now
        let result = try await reportingProgress(of: heartbeat, for: id) {
            try await self.watched(heartbeat: heartbeat, deadline: deadline, priority: .utility) {
                try await Self.scanInWorker(connector, record: record)
            }
        }
        logger.notice(
            "Connector scan completed: \(record.kind.rawValue, privacy: .public), changed \(result.changedDocuments.count, privacy: .public), present \(result.presentExternalIDs.count, privacy: .public), elapsed_ms \(Int(Date.now.timeIntervalSince(scanStartedAt) * 1_000), privacy: .public)"
        )
        if let latest = await repository.record(id: id), latest.status == .paused {
            return FileBackedSyncOutcome(record: latest, changedExternalIDs: [])
        }

        var committed = record
        committed.configuration.fileFingerprints = result.fingerprints
        committed.configuration.initialSyncCompleted = true
        Self.markSucceeded(&committed, at: .now)

        // Most refreshes find nothing changed. Reconciling anyway re-counts
        // every document, chunk and search row of the source inside one
        // transaction, which for a large folder holds the database, and every
        // question waiting on it, for the length of that count.
        if let priorVerifiedHealth,
           Self.isUnchanged(result, since: record, verifiedAs: priorVerifiedHealth),
           let health = try await repository.confirmUnchangedSourceGeneration(record: committed) {
            committed.documentCount = health.documentCount
            logger.info("Connector incremental sync found no changes: \(record.kind.rawValue, privacy: .public), count \(health.documentCount, privacy: .public)")
            return FileBackedSyncOutcome(record: committed, changedExternalIDs: [])
        }

        if !result.changedDocuments.isEmpty {
            // The commit is one transaction with no intermediate state to report.
            await repository.updateSyncProgress(
                id: id,
                to: "Saving \(result.changedDocuments.count) changed items to the index"
            )
        }
        let health = try await repository.commitReconciledSourceGeneration(
            record: committed,
            changedDocuments: result.changedDocuments,
            presentExternalIDs: result.presentExternalIDs
        )
        committed.documentCount = health.documentCount
        logger.info("Connector incremental sync saved: \(record.kind.rawValue, privacy: .public), count \(health.documentCount, privacy: .public)")
        return FileBackedSyncOutcome(
            record: committed,
            changedExternalIDs: Set(result.changedDocuments.map(\.externalID))
        )
    }

    /// True when a scan describes exactly the generation already verified for
    /// the source: no document to write, the same files with the same sizes and
    /// modification dates, and as many documents as the index holds. A document
    /// that is new, modified or removed breaks at least one of the three.
    private static func isUnchanged(
        _ result: FileBackedSyncResult,
        since record: ConnectorRecord,
        verifiedAs health: ConnectorIndexHealth
    ) -> Bool {
        result.changedDocuments.isEmpty
            && result.fingerprints == record.configuration.fileFingerprints
            && Set(result.presentExternalIDs).count == health.documentCount
    }

    private static func markSucceeded(_ record: inout ConnectorRecord, at date: Date) {
        record.status = .ready
        record.lastSuccessfulSync = date
        record.syncProgress = nil
        record.consecutiveSyncFailures = nil
        record.lastSyncFailure = nil
    }

    private static func markFailed(_ record: inout ConnectorRecord, at date: Date) {
        record.status = .failed
        record.consecutiveSyncFailures = (record.consecutiveSyncFailures ?? 0) + 1
        record.lastSyncFailure = date
    }

    private func watched<T: Sendable>(
        heartbeat: SyncHeartbeat,
        deadline: ContinuousClock.Instant,
        priority: TaskPriority? = nil,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await SyncWatchdog.run(
            stallTimeout: syncTimeout,
            deadline: deadline,
            maximumDuration: maximumSyncDuration,
            heartbeat: heartbeat,
            priority: priority,
            operation: operation
        )
    }

    /// Mirrors the heartbeat's progress into the record the source list polls
    /// for as long as `operation` runs.
    private func reportingProgress<T: Sendable>(
        of heartbeat: SyncHeartbeat,
        for sourceID: UUID,
        during operation: () async throws -> T
    ) async throws -> T {
        let repository = self.repository
        let reporter = Task {
            var lastReported: SyncProgress?
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    return
                }
                guard let progress = heartbeat.progress, progress != lastReported else { continue }
                lastReported = progress
                await repository.updateSyncProgress(id: sourceID, to: progress.description)
            }
        }
        // Wait for the reporter to stop before returning, so a late progress
        // write cannot land on top of the sync's final state.
        do {
            let value = try await operation()
            reporter.cancel()
            await reporter.value
            return value
        } catch {
            reporter.cancel()
            await reporter.value
            throw error
        }
    }

    private func waitForActiveSync(id: UUID) async throws -> ConnectorRecord {
        let waiterID = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation {
                (continuation: CheckedContinuation<Result<ConnectorRecord, Error>, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .failure(CancellationError()))
                } else {
                    activeSyncWaiters[id, default: [:]][waiterID] = continuation
                }
            }
        } onCancel: {
            Task {
                await self.cancelActiveSyncWaiter(sourceID: id, waiterID: waiterID)
            }
        }
        return try result.get()
    }

    private func cancelActiveSyncWaiter(sourceID: UUID, waiterID: UUID) {
        guard let continuation = activeSyncWaiters[sourceID]?.removeValue(forKey: waiterID) else {
            return
        }
        if activeSyncWaiters[sourceID]?.isEmpty == true {
            activeSyncWaiters[sourceID] = nil
        }
        continuation.resume(returning: .failure(CancellationError()))
    }

    private func finishActiveSync(
        id: UUID,
        result: Result<ConnectorRecord, Error>
    ) {
        activeSyncIDs.remove(id)
        guard let waiters = activeSyncWaiters.removeValue(forKey: id)?.values else {
            return
        }
        for continuation in waiters {
            continuation.resume(returning: result)
        }
    }

    private func syncBatches(
        using connector: any BatchedSourceConnector,
        record initialRecord: ConnectorRecord,
        heartbeat: SyncHeartbeat,
        deadline: ContinuousClock.Instant
    ) async throws -> ConnectorRecord {
        var record = initialRecord
        var changedExternalIDs = Set<String>()

        while true {
            try Task.checkCancellation()
            let worker = connector
            let batchRecord = record
            // Every batch is progress, so each gets a full stall window; the
            // deadline still bounds the sync as a whole.
            let batch = try await watched(heartbeat: heartbeat, deadline: deadline) {
                try await Self.batchInWorker(worker, record: batchRecord)
            }
            if let latest = await repository.record(id: record.id), latest.status == .paused {
                return latest
            }
            let batchChangedExternalIDs = await repository.changedExternalIDs(for: record.id, incoming: batch.documents)
            changedExternalIDs.formUnion(batchChangedExternalIDs)
            let documentCount = try await repository.mergeDocuments(
                for: record.id,
                with: batch.documents,
                updateSearchIndex: false
            )
            record.documentCount = documentCount
            record.configuration.syncOffset = batch.nextOffset
            record.configuration.initialSyncCompleted = batch.initialSyncCompleted
            // Photos uses the same compact syncing treatment as the other
            // source cards; its internal batches remain unchanged.
            record.syncProgress = record.kind == .photos ? nil : batch.progressDescription
            record.status = .syncing
            try await repository.save(record)

            guard batch.nextOffset != nil else { break }
            // Let the app and other connector tasks make progress between batches.
            try await Task.sleep(for: .milliseconds(75))
        }

        Self.markSucceeded(&record, at: .now)
        record.configuration.syncOffset = nil
        record.configuration.initialSyncCompleted = true
        let health = try await repository.commitSourceGeneration(
            record: record,
            documents: await repository.documents(for: record.id)
        )
        record.documentCount = health.documentCount
        let changedChunkIDs = await repository.indexedChunkIDs(for: record.id, externalIDs: changedExternalIDs)
        await indexingJobs?.enqueue(sourceID: record.id, changedChunkIDs: changedChunkIDs)
        logger.info("Connector batch sync saved: \(record.kind.rawValue, privacy: .public), count \(record.documentCount, privacy: .public)")
        return record
    }

    func pause(id: UUID) async throws {
        guard var record = await repository.record(id: id) else { return }
        record.status = .paused
        try await repository.save(record)
    }

    func resume(id: UUID) async throws {
        guard var record = await repository.record(id: id) else { return }
        record.status = .syncing
        record.lastError = nil
        try await repository.save(record)
    }

    func remove(id: UUID) async throws {
        await indexingJobs?.cancel(sourceID: id)
        try await repository.remove(id: id)
    }

    nonisolated private static func syncInWorker(
        _ connector: any SourceConnector,
        record: ConnectorRecord
    ) async throws -> [ConnectorDocument] {
        try await connector.sync(record: record)
    }

    nonisolated private static func batchInWorker(
        _ connector: any BatchedSourceConnector,
        record: ConnectorRecord
    ) async throws -> ConnectorSyncBatch {
        try await connector.syncBatch(record: record)
    }

    nonisolated private static func scanInWorker(
        _ connector: any FileBackedSourceConnector,
        record: ConnectorRecord
    ) async throws -> FileBackedSyncResult {
        try await connector.scan(record: record)
    }
}

private extension ConnectorError {
    var isAuthorizationFailure: Bool {
        if case .permissionDenied = self { return true }
        return false
    }
}
