import Foundation
import OSLog

/// Runs the durable background work that follows a verified source commit:
/// embeddings and deterministic graph extraction.
///
/// Embedding work is derived from the index itself, not from a job's chunk
/// list: an embedding job means "bring this source's vectors up to date", and
/// what is missing is whatever has no vector for the current index identifier
/// (`EmbeddingIndex.currentIdentifier`). Each stored batch is therefore its own
/// checkpoint; a crash, a failure or a re-sync that replaces chunks only leaves
/// chunks that the next pass finds again.
actor IndexingJobCoordinator {
    struct Configuration: Sendable {
        /// Chunks sent in one `/api/embed` request.
        var embeddingBatchSize = 32
        /// Failed attempts in a row on one batch before that batch is given up.
        var maximumEmbeddingAttempts = 5
        /// Delay before the second attempt; doubles for each further attempt.
        var initialRetryDelay: Duration = .seconds(2)
        var maximumRetryDelay: Duration = .seconds(60)
        /// After a job fails, how long this process leaves that source's
        /// embedding work alone (all embedding work, when the model or Ollama
        /// itself is the problem). Shorter than the five-minute refresh cycle,
        /// so the next cycle retries. A relaunch retries immediately.
        var failureCooldown: Duration = .seconds(240)

        init() {}
    }

    typealias Sleeper = @Sendable (Duration) async throws -> Void
    typealias Clock = @Sendable () -> Date

    private let logger = Logger(subsystem: "com.macbrain.app", category: "indexing-jobs")
    private let database: NotchBrainDatabase
    private let configuration: Configuration
    private let sleep: Sleeper
    private let now: Clock

    /// The single app-wide drain. Ollama's runner crashed when several sources
    /// embedded at once, so there is never more than one embed request in flight.
    private var drainTask: Task<Void, Never>?
    private var rerunRequested = false
    private var latestRequest: DrainRequest?
    private var sourceRetryNotBefore: [UUID: Date] = [:]
    private var embeddingResumeNotBefore: Date?

    init(database: NotchBrainDatabase) {
        self.init(database: database, configuration: Configuration())
    }

    init(
        database: NotchBrainDatabase,
        configuration: Configuration,
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
        now: @escaping Clock = { Date.now }
    ) {
        self.database = database
        self.configuration = configuration
        self.sleep = sleep
        self.now = now
    }

    func enqueue(sourceID: UUID, changedChunkIDs: [UUID]) async {
        guard !changedChunkIDs.isEmpty else { return }
        for kind in IndexingJobKind.allCases {
            let job = IndexingJob(sourceID: sourceID, kind: kind, chunkIDs: changedChunkIDs)
            try? await database.save(job: job)
        }
    }

    func cancel(sourceID: UUID) async {
        guard let jobs = try? await database.indexingJobs(sourceID: sourceID) else { return }
        for var job in jobs where job.state == .pending || job.state == .processing {
            job.state = .cancelled
            job.detail = "Cancelled because the source changed or was removed."
            job.updatedAt = .now
            try? await database.save(job: job)
        }
    }

    /// Queues the embedding backfill, then works through every open job.
    ///
    /// All callers share one serial drain. A call that arrives while the drain
    /// is running asks it for another pass and returns immediately; a call
    /// that starts the drain waits for it, including those extra passes.
    func processPending(using provider: any InferenceProvider, embeddingModel: String) async {
        latestRequest = DrainRequest(provider: provider, embeddingModel: embeddingModel)
        guard drainTask == nil else {
            rerunRequested = true
            return
        }
        let task = Task { await self.drain() }
        drainTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Stops the drain between batches. Interrupted embedding jobs go back to
    /// pending and resume from the vectors already stored.
    func cancelProcessing() async {
        guard let task = drainTask else { return }
        task.cancel()
        await task.value
    }

    /// Returns once no drain is running. `processPending` does not wait when
    /// another caller already owns the drain; this does.
    func waitUntilIdle() async {
        while let task = drainTask {
            await task.value
        }
    }

    private func drain() async {
        repeat {
            rerunRequested = false
            guard let request = latestRequest else { break }
            await runPass(request)
        } while rerunRequested && !Task.isCancelled
        drainTask = nil
    }

    private func runPass(_ request: DrainRequest) async {
        let indexIdentifier = EmbeddingIndex.currentIdentifier(embeddingModel: request.embeddingModel)
        let passStartedAt = now()
        sourceRetryNotBefore = sourceRetryNotBefore.filter { $0.value > passStartedAt }
        if let resumeAt = embeddingResumeNotBefore, resumeAt <= passStartedAt {
            embeddingResumeNotBefore = nil
        }
        var embeddingIsHalted = request.embeddingModel.isEmpty || embeddingResumeNotBefore != nil

        if !request.embeddingModel.isEmpty,
           (try? await database.metadata(EmbeddingIndex.metadataKey)) != indexIdentifier {
            try? await database.setMetadata(EmbeddingIndex.metadataKey, value: indexIdentifier)
        }

        if !embeddingIsHalted,
           let queued = try? await database.queueEmbeddingBackfill(
               indexIdentifier: indexIdentifier,
               excludingSourceIDs: Set(sourceRetryNotBefore.keys),
               now: passStartedAt
           ),
           !queued.isEmpty {
            logger.notice(
                "Embedding backfill queued: sources \(queued.count, privacy: .public), chunks \(queued.values.reduce(0, +), privacy: .public)"
            )
        }

        guard let jobs = try? await database.pendingIndexingJobs() else { return }
        for job in jobs {
            guard !Task.isCancelled else { return }
            switch job.kind {
            case .graphExtraction:
                await processGraphExtraction(job)
            case .embedding:
                guard !embeddingIsHalted, sourceRetryNotBefore[job.sourceID] == nil else { continue }
                let outcome = await processEmbedding(
                    job,
                    using: request.provider,
                    embeddingModel: request.embeddingModel,
                    indexIdentifier: indexIdentifier
                )
                switch outcome {
                case .finished:
                    break
                case .paused:
                    return
                case .failed(let stopsEmbeddingPass):
                    let retryAt = now().addingTimeInterval(configuration.failureCooldown.timeInterval)
                    sourceRetryNotBefore[job.sourceID] = retryAt
                    if stopsEmbeddingPass {
                        embeddingIsHalted = true
                        embeddingResumeNotBefore = retryAt
                    }
                }
            }
        }
    }

    private func processEmbedding(
        _ queuedJob: IndexingJob,
        using provider: any InferenceProvider,
        embeddingModel: String,
        indexIdentifier: String
    ) async -> EmbeddingJobOutcome {
        var job = queuedJob
        guard await sourceExists(job.sourceID) else {
            await cancelForMissingSource(job)
            return .finished
        }
        job.state = .processing
        job.attempts += 1
        job.detail = "Embedding chunks in batches of \(configuration.embeddingBatchSize)."
        job.updatedAt = now()
        guard await checkpoint(job) else { return .finished }

        let inputConfiguration = EmbeddingModelConfiguration.resolve(embeddingModel)
        var cursor: UUID?
        var embeddedCount = 0
        var abandonedChunkCount = 0
        var abandonedBatchesInARow = 0
        var failedAttempts = 0
        var lastFailure: (kind: EmbeddingFailure, description: String)?

        while true {
            guard !Task.isCancelled else { return await pause(job, embeddedCount: embeddedCount) }

            let batch: [EmbeddingWorkItem]
            do {
                batch = try await database.chunksMissingEmbedding(
                    sourceID: job.sourceID,
                    indexIdentifier: indexIdentifier,
                    afterChunkID: cursor,
                    limit: configuration.embeddingBatchSize
                )
            } catch {
                return await fail(
                    job,
                    embeddedCount: embeddedCount,
                    abandonedChunkCount: abandonedChunkCount,
                    failure: (.unknown, error.localizedDescription)
                )
            }
            guard let lastItem = batch.last else { break }

            do {
                // Each chunk is embedded with the model's document prefix and a
                // one-line header (title, date, kind of source).
                let vectors = try await provider.embeddings(
                    model: embeddingModel,
                    input: batch.map(inputConfiguration.documentInput(for:))
                )
                guard vectors.count == batch.count, vectors.allSatisfy({ !$0.values.isEmpty }) else {
                    throw IncompleteEmbeddingBatch()
                }
                try Task.checkCancellation()
                // One transaction per batch: this is the durable progress a
                // crash or relaunch resumes from.
                embeddedCount += try await database.saveEmbeddings(
                    zip(batch, vectors).map { item, vector in
                        StoredEmbedding(
                            chunkID: item.chunkID,
                            vector: inputConfiguration.storedVector(from: vector.values),
                            indexIdentifier: indexIdentifier,
                            updatedAt: now()
                        )
                    }
                )
                cursor = lastItem.chunkID
                failedAttempts = 0
                abandonedBatchesInARow = 0
                job.detail = "Embedded \(embeddedCount) chunks so far."
                job.updatedAt = now()
                _ = await checkpoint(job)
            } catch {
                let failure = EmbeddingFailure(error)
                if failure == .cancelled || Task.isCancelled {
                    return await pause(job, embeddedCount: embeddedCount)
                }
                failedAttempts += 1
                lastFailure = (failure, error.localizedDescription)

                if failure.isRetryable, failedAttempts < configuration.maximumEmbeddingAttempts {
                    job.attempts += 1
                    job.detail = "Retrying after a local embedding failure (attempt \(failedAttempts + 1) of \(configuration.maximumEmbeddingAttempts)); \(embeddedCount) chunks embedded so far."
                    job.updatedAt = now()
                    _ = await checkpoint(job)
                    do {
                        try await sleep(retryDelay(afterFailedAttempts: failedAttempts))
                    } catch {
                        return await pause(job, embeddedCount: embeddedCount)
                    }
                    continue
                }

                // This batch is given up for this job. A single batch the
                // model keeps rejecting must not starve the chunks after it,
                // so step over it; two in a row means the model itself is the
                // problem and the rest would only fail the same way.
                abandonedChunkCount += batch.count
                abandonedBatchesInARow += 1
                if failure.stopsEmbeddingPass || abandonedBatchesInARow >= 2 {
                    return await fail(
                        job,
                        embeddedCount: embeddedCount,
                        abandonedChunkCount: abandonedChunkCount,
                        failure: lastFailure,
                        stopsEmbeddingPass: true
                    )
                }
                cursor = lastItem.chunkID
                failedAttempts = 0
            }
        }

        guard await sourceExists(job.sourceID) else {
            await cancelForMissingSource(job)
            return .finished
        }
        guard abandonedChunkCount == 0 else {
            return await fail(
                job,
                embeddedCount: embeddedCount,
                abandonedChunkCount: abandonedChunkCount,
                failure: lastFailure
            )
        }
        job.state = .completed
        job.detail = embeddedCount == 0
            ? "Embeddings were already current."
            : "Embeddings saved for \(embeddedCount) chunks."
        job.updatedAt = now()
        _ = await checkpoint(job)
        let attempts = job.attempts
        logger.notice(
            "Embedding job completed: embedded \(embeddedCount, privacy: .public), attempts \(attempts, privacy: .public)"
        )
        return .finished
    }

    private func processGraphExtraction(_ queuedJob: IndexingJob) async {
        var job = queuedJob
        guard await sourceExists(job.sourceID) else {
            await cancelForMissingSource(job)
            return
        }
        job.state = .processing
        job.attempts += 1
        job.detail = "Processing local index work."
        job.updatedAt = .now
        guard await checkpoint(job) else { return }

        do {
            try Task.checkCancellation()
            // Deterministic evidence is extracted synchronously inside this durable background
            // job. A local chat model may enrich ambiguous text in a later job pass; it is
            // deliberately never invoked from search or the UI interaction path.
            let chunks = try await database.chunks(ids: job.chunkIDs)
            try await database.save(graph: DeterministicGraphExtractor().extract(from: chunks))
            job.detail = "Graph facts saved for \(chunks.count) chunks."
            job.state = .completed
        } catch is CancellationError {
            job.state = .cancelled
            job.detail = "Cancelled before local index work completed."
        } catch {
            job.state = .failed
            job.detail = "Local index work failed: \(error.localizedDescription)"
        }
        job.updatedAt = .now
        _ = await checkpoint(job)
    }

    private func retryDelay(afterFailedAttempts failedAttempts: Int) -> Duration {
        var delay = configuration.initialRetryDelay
        for _ in 1..<max(1, failedAttempts) {
            delay = min(delay * 2, configuration.maximumRetryDelay)
        }
        return min(delay, configuration.maximumRetryDelay)
    }

    /// Cancellation is not a failure: the job stays open and the next pass
    /// continues from the vectors already stored.
    private func pause(_ pausedJob: IndexingJob, embeddedCount: Int) async -> EmbeddingJobOutcome {
        var job = pausedJob
        job.state = .pending
        job.detail = "Paused after embedding \(embeddedCount) chunks; resumes on the next pass."
        job.updatedAt = now()
        _ = await checkpoint(job)
        return .paused
    }

    private func fail(
        _ failedJob: IndexingJob,
        embeddedCount: Int,
        abandonedChunkCount: Int,
        failure: (kind: EmbeddingFailure, description: String)?,
        stopsEmbeddingPass: Bool = false
    ) async -> EmbeddingJobOutcome {
        var job = failedJob
        job.state = .failed
        job.detail = "Local index work failed: \(failure?.description ?? "unknown error") "
            + "(embedded \(embeddedCount) chunks, \(abandonedChunkCount) chunks not embedded; "
            + "the backfill retries what is missing)."
        job.updatedAt = now()
        _ = await checkpoint(job)
        // Counts and an error category only: provider messages never go to the log.
        let category = failure?.kind.logLabel ?? "unknown"
        let attempts = job.attempts
        logger.error(
            "Embedding job failed: category \(category, privacy: .public), embedded \(embeddedCount, privacy: .public), not_embedded \(abandonedChunkCount, privacy: .public), attempts \(attempts, privacy: .public)"
        )
        return .failed(stopsEmbeddingPass: stopsEmbeddingPass)
    }

    private func cancelForMissingSource(_ orphanedJob: IndexingJob) async {
        var job = orphanedJob
        job.state = .cancelled
        job.detail = "Cancelled because its source no longer exists."
        job.updatedAt = now()
        _ = await checkpoint(job)
    }

    private func sourceExists(_ sourceID: UUID) async -> Bool {
        (try? await database.source(id: sourceID)) != nil
    }

    private func checkpoint(_ job: IndexingJob) async -> Bool {
        do {
            try await database.saveProgress(of: job)
            return true
        } catch {
            return false
        }
    }
}

private struct DrainRequest: Sendable {
    let provider: any InferenceProvider
    let embeddingModel: String
}

private enum EmbeddingJobOutcome {
    case finished
    case paused
    case failed(stopsEmbeddingPass: Bool)
}

private struct IncompleteEmbeddingBatch: LocalizedError {
    var errorDescription: String? { "The local embedding model returned incomplete results." }
}

/// What an embed failure means for the retry policy.
private enum EmbeddingFailure: Equatable {
    case cancelled
    /// No HTTP response: Ollama is not running, is restarting its runner, or
    /// the request timed out. Retry with backoff; if it persists, every other
    /// source would fail the same way.
    case unreachable
    /// 404: the embedding model is not installed. Retrying cannot help.
    case modelUnavailable
    /// Another 4xx: Ollama refused this input. Retrying cannot help, but
    /// other batches may still embed.
    case rejected
    /// 5xx (typically a crashed runner: `EOF`, `connection reset by peer`),
    /// or an unreadable or incomplete response. Retry with backoff.
    case serverFault
    case unknown

    init(_ error: Error) {
        if error is CancellationError {
            self = .cancelled
        } else if error is IncompleteEmbeddingBatch {
            self = .serverFault
        } else if let clientError = error as? OllamaClientError {
            switch clientError {
            case .cancelled: self = .cancelled
            case .connection, .timedOut: self = .unreachable
            case .malformedResponse: self = .serverFault
            case .server(let status, _):
                if status == 404 {
                    self = .modelUnavailable
                } else if (400..<500).contains(status) {
                    self = .rejected
                } else {
                    self = .serverFault
                }
            }
        } else {
            self = .unknown
        }
    }

    var isRetryable: Bool {
        switch self {
        case .unreachable, .serverFault, .unknown: true
        case .cancelled, .modelUnavailable, .rejected: false
        }
    }

    var stopsEmbeddingPass: Bool {
        switch self {
        case .unreachable, .modelUnavailable, .unknown: true
        case .cancelled, .rejected, .serverFault: false
        }
    }

    var logLabel: String {
        switch self {
        case .cancelled: "cancelled"
        case .unreachable: "unreachable"
        case .modelUnavailable: "model-unavailable"
        case .rejected: "rejected"
        case .serverFault: "server-fault"
        case .unknown: "other"
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = self.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
