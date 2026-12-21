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
///
/// One input the model cannot embed costs that one chunk. A batch that keeps
/// failing while Ollama is answering is split in half until the failing chunk
/// stands alone; that chunk is set aside (`recordEmbeddingFailure`) and the
/// rest of the source is embedded. Only Ollama being unreachable, the model
/// being missing, or the model failing on a fixed harmless input stops the
/// embedding work of a pass.
actor IndexingJobCoordinator {
    struct Configuration: Sendable {
        /// Chunks sent in one `/api/embed` request.
        var embeddingBatchSize = 32
        /// Failed attempts in a row on one batch before that batch is given up.
        var maximumEmbeddingAttempts = 5
        /// Attempts for each part of a given-up batch while it is being split
        /// to find the input the model cannot embed.
        var maximumBisectionAttempts = 2
        /// Delay before the second attempt; doubles for each further attempt.
        var initialRetryDelay: Duration = .seconds(2)
        var maximumRetryDelay: Duration = .seconds(60)
        /// After a job fails, how long this process leaves that source's
        /// embedding work alone (all embedding work, when the model or Ollama
        /// itself is the problem). Shorter than the five-minute refresh cycle,
        /// so the next cycle retries. A relaunch retries immediately.
        var failureCooldown: Duration = .seconds(240)
        /// How long a chunk the model could not embed is set aside before it
        /// is tried again; doubles on every further failure, up to the maximum.
        var skippedChunkRetryDelay: Duration = .seconds(3_600)
        var maximumSkippedChunkRetryDelay: Duration = .seconds(86_400)
        /// Chunks set aside one after another, with none embedded in between,
        /// before the source's job stops for this pass. Bounds the requests a
        /// model that rejects most of a source can draw; other sources go on.
        var maximumSkippedChunksInARow = 8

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

    /// Queues the embedding backfill, then works through every open job, and
    /// returns once no drain is running.
    ///
    /// All callers share one serial drain. A call that arrives while the drain
    /// is running asks it for another pass and waits for that pass too. No
    /// caller holds UI state while it waits: the store runs this in the
    /// background.
    ///
    /// Returns when embedding work that failed becomes eligible again, or nil
    /// if nothing is waiting on a cooldown. The caller schedules the next pass
    /// for that time; nothing else would start one before the next sync.
    @discardableResult
    func processPending(using provider: any InferenceProvider, embeddingModel: String) async -> Date? {
        latestRequest = DrainRequest(provider: provider, embeddingModel: embeddingModel)
        guard drainTask == nil else {
            rerunRequested = true
            await waitUntilIdle()
            return nextRetryDate
        }
        let task = Task { await self.drain() }
        drainTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return nextRetryDate
    }

    /// Stops the drain between batches. Interrupted jobs go back to pending;
    /// embedding resumes from the vectors already stored.
    func cancelProcessing() async {
        guard let task = drainTask else { return }
        task.cancel()
        await task.value
    }

    /// Returns once no drain is running.
    func waitUntilIdle() async {
        while let task = drainTask {
            await task.value
        }
    }

    /// The earliest end of a failure cooldown, if any work is waiting on one.
    private var nextRetryDate: Date? {
        (Array(sourceRetryNotBefore.values) + [embeddingResumeNotBefore].compactMap { $0 }).min()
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
        var run = EmbeddingRun(
            job: queuedJob,
            provider: provider,
            embeddingModel: embeddingModel,
            indexIdentifier: indexIdentifier
        )
        guard await sourceExists(run.job.sourceID) else {
            await cancelForMissingSource(run.job)
            return .finished
        }
        run.job.state = .processing
        run.job.attempts += 1
        run.job.detail = "Embedding chunks in batches of \(configuration.embeddingBatchSize)."
        run.job.updatedAt = now()
        guard await checkpoint(run.job) else { return .finished }

        var cursor: UUID?
        while true {
            guard !Task.isCancelled else { return await pause(run) }

            let batch: [EmbeddingWorkItem]
            do {
                batch = try await database.chunksMissingEmbedding(
                    sourceID: run.job.sourceID,
                    indexIdentifier: indexIdentifier,
                    afterChunkID: cursor,
                    limit: configuration.embeddingBatchSize,
                    now: now()
                )
            } catch {
                return await fail(run, stop: EmbeddingStop(
                    failure: EmbeddingAttemptFailure(kind: .storage, description: error.localizedDescription),
                    stopsEmbeddingPass: false
                ))
            }
            guard let lastItem = batch.last else { break }

            switch await embed(batch, attemptLimit: configuration.maximumEmbeddingAttempts, run: &run) {
            case .done:
                // Every chunk of the batch is now stored or set aside.
                cursor = lastItem.chunkID
            case .paused:
                return await pause(run)
            case .stopped(let stop):
                return await fail(run, stop: stop)
            }
        }

        guard await sourceExists(run.job.sourceID) else {
            await cancelForMissingSource(run.job)
            return .finished
        }
        run.job.state = .completed
        if run.skippedCount > 0 {
            run.job.detail = "Embeddings saved for \(run.embeddedCount) chunks; "
                + "\(run.skippedCount) could not be embedded and were set aside for a later retry."
        } else if run.embeddedCount == 0 {
            run.job.detail = "Embeddings were already current."
        } else {
            run.job.detail = "Embeddings saved for \(run.embeddedCount) chunks."
        }
        run.job.updatedAt = now()
        _ = await checkpoint(run.job)
        let (embedded, skipped, attempts) = (run.embeddedCount, run.skippedCount, run.job.attempts)
        logger.notice(
            "Embedding job completed: embedded \(embedded, privacy: .public), set_aside \(skipped, privacy: .public), attempts \(attempts, privacy: .public)"
        )
        return .finished
    }

    /// Embeds and stores `items`. If the request keeps failing while Ollama is
    /// answering, the range is split in half until the chunk the model cannot
    /// embed stands alone, so it costs only itself.
    private func embed(
        _ items: [EmbeddingWorkItem],
        attemptLimit: Int,
        run: inout EmbeddingRun
    ) async -> EmbeddingRangeResult {
        switch await store(items, attemptLimit: attemptLimit, run: &run) {
        case .stored:
            return .done
        case .paused:
            return .paused
        case .failed(let failure):
            if let stop = EmbeddingStop(endingJobAfter: failure) { return .stopped(stop) }
            guard items.count > 1 else {
                return await setAsideIfModelWorks(items[0], run: &run)
            }
            let middle = items.count / 2
            for half in [Array(items[..<middle]), Array(items[middle...])] {
                guard !Task.isCancelled else { return .paused }
                let result = await embed(half, attemptLimit: configuration.maximumBisectionAttempts, run: &run)
                guard case .done = result else { return result }
            }
            return .done
        }
    }

    /// One chunk failed on its own. A crashed or broken model fails every
    /// chunk the same way, so the chunk is only blamed after the model has
    /// embedded a fixed harmless input and then failed this chunk once more.
    private func setAsideIfModelWorks(
        _ item: EmbeddingWorkItem,
        run: inout EmbeddingRun
    ) async -> EmbeddingRangeResult {
        switch await vectors(
            for: [Self.modelCheckInput],
            attemptLimit: configuration.maximumEmbeddingAttempts,
            run: &run
        ) {
        case .paused:
            return .paused
        case .failed(let failure):
            // The model cannot embed anything right now. No chunk is to blame
            // and every other source would fail the same way.
            return .stopped(EmbeddingStop(failure: failure, stopsEmbeddingPass: true))
        case .vectors:
            break
        }

        switch await store([item], attemptLimit: 1, run: &run) {
        case .stored:
            return .done
        case .paused:
            return .paused
        case .failed(let failure):
            if let stop = EmbeddingStop(endingJobAfter: failure) { return .stopped(stop) }
            do {
                try await database.recordEmbeddingFailure(
                    chunkID: item.chunkID,
                    indexIdentifier: run.indexIdentifier,
                    category: failure.kind.logLabel,
                    initialRetryDelay: configuration.skippedChunkRetryDelay.timeInterval,
                    maximumRetryDelay: configuration.maximumSkippedChunkRetryDelay.timeInterval,
                    now: now()
                )
            } catch {
                return .stopped(EmbeddingStop(
                    failure: EmbeddingAttemptFailure(kind: .storage, description: error.localizedDescription),
                    stopsEmbeddingPass: false
                ))
            }
            run.skippedCount += 1
            run.skippedInARow += 1
            guard run.skippedInARow < configuration.maximumSkippedChunksInARow else {
                return .stopped(EmbeddingStop(failure: failure, stopsEmbeddingPass: false))
            }
            return .done
        }
    }

    /// Requests vectors for `items` and stores them in one transaction: the
    /// durable progress a crash or relaunch resumes from.
    private func store(
        _ items: [EmbeddingWorkItem],
        attemptLimit: Int,
        run: inout EmbeddingRun
    ) async -> EmbeddingStoreResult {
        let vectors: [InferenceEmbedding]
        switch await self.vectors(for: items.map(\.text), attemptLimit: attemptLimit, run: &run) {
        case .vectors(let received): vectors = received
        case .paused: return .paused
        case .failed(let failure): return .failed(failure)
        }
        do {
            let storedCount = try await database.saveEmbeddings(
                zip(items, vectors).map { item, vector in
                    StoredEmbedding(
                        chunkID: item.chunkID,
                        vector: vector.values,
                        indexIdentifier: run.indexIdentifier,
                        updatedAt: now()
                    )
                }
            )
            run.embeddedCount += storedCount
            if storedCount > 0 { run.skippedInARow = 0 }
        } catch {
            return .failed(EmbeddingAttemptFailure(kind: .storage, description: error.localizedDescription))
        }
        run.job.detail = "Embedded \(run.embeddedCount) chunks so far."
        run.job.updatedAt = now()
        _ = await checkpoint(run.job)
        return .stored
    }

    /// One embed request for `texts`, retried with exponential backoff while
    /// the failure is one that waiting can fix. This is the only place indexing
    /// calls the provider, and it sends one request at a time.
    private func vectors(
        for texts: [String],
        attemptLimit: Int,
        run: inout EmbeddingRun
    ) async -> EmbeddingRequestResult {
        var failedAttempts = 0
        while true {
            guard !Task.isCancelled else { return .paused }
            do {
                // No retry inside the provider: the attempts counted here are
                // the requests Ollama actually receives.
                let vectors = try await run.provider.embeddingsOnce(model: run.embeddingModel, input: texts)
                guard vectors.count == texts.count, vectors.allSatisfy({ !$0.values.isEmpty }) else {
                    throw IncompleteEmbeddingBatch()
                }
                try Task.checkCancellation()
                return .vectors(vectors)
            } catch {
                let kind = EmbeddingFailure(error)
                if kind == .cancelled || Task.isCancelled { return .paused }
                failedAttempts += 1
                guard kind.isRetryable, failedAttempts < attemptLimit else {
                    return .failed(EmbeddingAttemptFailure(kind: kind, description: error.localizedDescription))
                }
                run.job.attempts += 1
                run.job.detail = "Retrying after a local embedding failure (attempt \(failedAttempts + 1) of \(attemptLimit)); \(run.embeddedCount) chunks embedded so far."
                run.job.updatedAt = now()
                _ = await checkpoint(run.job)
                do {
                    try await sleep(retryDelay(afterFailedAttempts: failedAttempts))
                } catch {
                    return .paused
                }
            }
        }
    }

    /// A fixed, content-free input. If the model cannot embed this, the model
    /// is the problem, not the chunk that failed just before it.
    private static let modelCheckInput = "NotchBrain embedding model check"

    private func processGraphExtraction(_ queuedJob: IndexingJob) async {
        var job = queuedJob
        guard await sourceExists(job.sourceID) else {
            await cancelForMissingSource(job)
            return
        }
        job.state = .processing
        job.attempts += 1
        job.detail = "Processing local index work."
        job.updatedAt = now()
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
            // The app is quitting. Nothing re-queues a cancelled job, so it
            // stays open and the next pass runs it.
            job.state = .pending
            job.detail = "Paused before local index work completed; resumes on the next pass."
        } catch {
            job.state = .failed
            job.detail = "Local index work failed: \(error.localizedDescription)"
        }
        job.updatedAt = now()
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
    private func pause(_ run: EmbeddingRun) async -> EmbeddingJobOutcome {
        var job = run.job
        job.state = .pending
        job.detail = "Paused after embedding \(run.embeddedCount) chunks; resumes on the next pass."
        job.updatedAt = now()
        _ = await checkpoint(job)
        return .paused
    }

    private func fail(_ run: EmbeddingRun, stop: EmbeddingStop) async -> EmbeddingJobOutcome {
        var job = run.job
        job.state = .failed
        job.detail = "Local index work failed: \(stop.failure.description) "
            + "(embedded \(run.embeddedCount) chunks, \(run.skippedCount) set aside; "
            + "the backfill retries what is missing)."
        job.updatedAt = now()
        _ = await checkpoint(job)
        // Counts and an error category only: provider messages never go to the log.
        let category = stop.failure.kind.logLabel
        let (embedded, skipped, attempts) = (run.embeddedCount, run.skippedCount, job.attempts)
        logger.error(
            "Embedding job failed: category \(category, privacy: .public), embedded \(embedded, privacy: .public), set_aside \(skipped, privacy: .public), attempts \(attempts, privacy: .public)"
        )
        return .failed(stopsEmbeddingPass: stop.stopsEmbeddingPass)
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

/// The state of one embedding job while it runs.
private struct EmbeddingRun {
    var job: IndexingJob
    let provider: any InferenceProvider
    let embeddingModel: String
    let indexIdentifier: String
    var embeddedCount = 0
    var skippedCount = 0
    var skippedInARow = 0
}

private struct EmbeddingAttemptFailure {
    let kind: EmbeddingFailure
    let description: String
}

/// Why an embedding job ends early, and whether the cause would fail every
/// other source too.
private struct EmbeddingStop {
    let failure: EmbeddingAttemptFailure
    let stopsEmbeddingPass: Bool

    init(failure: EmbeddingAttemptFailure, stopsEmbeddingPass: Bool) {
        self.failure = failure
        self.stopsEmbeddingPass = stopsEmbeddingPass
    }

    /// Nil when the failure may be down to the input, which is settled by
    /// splitting the batch instead of ending the job.
    init?(endingJobAfter failure: EmbeddingAttemptFailure) {
        if failure.kind.stopsEmbeddingPass {
            self.init(failure: failure, stopsEmbeddingPass: true)
        } else if failure.kind == .storage {
            self.init(failure: failure, stopsEmbeddingPass: false)
        } else {
            return nil
        }
    }
}

private enum EmbeddingRequestResult {
    case vectors([InferenceEmbedding])
    case paused
    case failed(EmbeddingAttemptFailure)
}

private enum EmbeddingStoreResult {
    case stored
    case paused
    case failed(EmbeddingAttemptFailure)
}

private enum EmbeddingRangeResult {
    /// Every chunk of the range is stored or set aside.
    case done
    case paused
    case stopped(EmbeddingStop)
}

private struct IncompleteEmbeddingBatch: LocalizedError {
    var errorDescription: String? { "The local embedding model returned incomplete results." }
}

/// What an embed failure means for the retry policy.
private enum EmbeddingFailure: Equatable {
    case cancelled
    /// No HTTP response: Ollama is not running or the request timed out.
    /// Retry with backoff; if it persists, every other source would fail the
    /// same way.
    case unreachable
    /// 404: the embedding model is not installed. Retrying cannot help.
    case modelUnavailable
    /// Another 4xx: Ollama refused this request. Retrying cannot help; the
    /// batch is split to find the input it refuses.
    case rejected
    /// 5xx (typically a crashed runner: `EOF`, `connection reset by peer`),
    /// or an unreadable or incomplete response. Retry with backoff, then
    /// split the batch.
    case serverFault
    /// The local database could not read or store the batch. Not the model's
    /// doing, so other sources are still tried.
    case storage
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
        case .cancelled, .modelUnavailable, .rejected, .storage: false
        }
    }

    /// Whether this failure alone shows that no source can be embedded now.
    /// Everything else is settled by `setAsideIfModelWorks`.
    var stopsEmbeddingPass: Bool {
        switch self {
        case .unreachable, .modelUnavailable: true
        case .cancelled, .rejected, .serverFault, .storage, .unknown: false
        }
    }

    var logLabel: String {
        switch self {
        case .cancelled: "cancelled"
        case .unreachable: "unreachable"
        case .modelUnavailable: "model-unavailable"
        case .rejected: "rejected"
        case .serverFault: "server-fault"
        case .storage: "storage"
        case .unknown: "other"
        }
    }
}
