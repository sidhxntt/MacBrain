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
///
/// A batch that times out is handled the same way once the fixed input shows
/// Ollama is still answering, and the batches after it are made smaller, so a
/// slow machine finds the size it can embed inside the request timeout.
///
/// A long job does not hold up the rest: every `batchesBeforeYield` batches it
/// steps aside if other index work is open, and continues after that work.
actor IndexingJobCoordinator {
    struct Configuration: Sendable {
        /// Chunks sent in one `/api/embed` request.
        var embeddingBatchSize = 32
        /// Failed attempts in a row on one batch before that batch is given up.
        var maximumEmbeddingAttempts = 5
        /// Attempts for each part of a given-up batch while it is being split
        /// to find the input the model cannot embed.
        var maximumBisectionAttempts = 2
        /// Attempts on a batch whose request times out. Each one waits out
        /// the whole request timeout, so there are fewer of them.
        var maximumTimeoutAttempts = 2
        /// Batches one job embeds before it checks whether other index work
        /// is open and, if so, steps aside until the next pass. At 32 chunks a
        /// batch this is about 2,000 chunks.
        var batchesBeforeYield = 64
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
        /// Most chunks that get a vector across all folder sources together.
        /// Folder documents are embedded in one priority order
        /// (`EmbeddingPriority`) and the rest stay searchable by keyword only.
        /// See `EmbeddingBudget`.
        var folderEmbeddingChunkLimit = EmbeddingBudget.defaultFolderChunkLimit
        /// Chunks one graph-extraction page loads, extracts and saves in one
        /// transaction. Bounds memory and how long the database is held.
        var graphExtractionPageSize = 500
        /// Vectors of an earlier embedding model version deleted in one
        /// transaction. Bounds how long the database is held.
        var staleVectorDeletionPageSize = 5_000
        /// Pages a graph job does before it checks for other open index work
        /// and, if there is any, steps aside until the next pass.
        var graphPagesBeforeYield = 4

        init() {}

        /// The defaults, with the folder embedding budget read from
        /// `EmbeddingBudget.folderChunkLimitDefaultsKey` when it is set.
        init(defaults: UserDefaults) {
            self.init()
            folderEmbeddingChunkLimit = EmbeddingBudget.folderChunkLimit(defaults: defaults)
        }
    }

    typealias Sleeper = @Sendable (Duration) async throws -> Void
    typealias Clock = @Sendable () -> Date

    private let logger = Logger(subsystem: "com.macbrain.app", category: "indexing-jobs")
    private let database: MacBrainDatabase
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
    /// The batch size the last job ended on, when timeouts made it smaller
    /// than the configured one. Slowness belongs to the machine, not to one
    /// job, so later jobs in this process start from it.
    private var learnedEmbeddingBatchSize: Int?
    private var embeddedChunkCountBySource: [UUID: Int] = [:]
    /// Output sizes seen from models (by canonical name) whose output did not
    /// have the size their configuration expects; such vectors are stored
    /// under an identifier naming the size they really have.
    private var learnedOutputDimensions: [String: Int] = [:]
    /// Output-size changes seen in the current drain. A model that keeps
    /// changing size must not keep the drain restarting.
    private var outputDimensionChangesInDrain = 0

    init(database: MacBrainDatabase) {
        self.init(database: database, configuration: Configuration(defaults: .standard))
    }

    init(
        database: MacBrainDatabase,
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

    /// Chunks embedded per source since this process started, less the vectors
    /// deleted because the embedding model changed. The jobs keep these counts
    /// anyway, so reading progress costs no database query.
    func embeddedChunkCounts() -> [UUID: Int] {
        embeddedChunkCountBySource
    }

    /// The earliest end of a failure cooldown, if any work is waiting on one.
    private var nextRetryDate: Date? {
        (Array(sourceRetryNotBefore.values) + [embeddingResumeNotBefore].compactMap { $0 }).min()
    }

    private func drain() async {
        outputDimensionChangesInDrain = 0
        repeat {
            rerunRequested = false
            guard let request = latestRequest else { break }
            await runPass(request)
        } while rerunRequested && !Task.isCancelled
        drainTask = nil
    }

    private func runPass(_ request: DrainRequest) async {
        let passStartedAt = now()
        sourceRetryNotBefore = sourceRetryNotBefore.filter { $0.value > passStartedAt }
        if let resumeAt = embeddingResumeNotBefore, resumeAt <= passStartedAt {
            embeddingResumeNotBefore = nil
        }
        var embeddingIsHalted = request.embeddingModel.isEmpty || embeddingResumeNotBefore != nil
        if !embeddingIsHalted {
            await recheckLearnedOutputDimension(request)
            if await !dropVectorsOfAnotherModelVersion(request) { embeddingIsHalted = true }
        }
        let indexIdentifier = await currentIndexIdentifier(embeddingModel: request.embeddingModel)

        if !request.embeddingModel.isEmpty,
           (try? await database.metadata(EmbeddingIndex.metadataKey)) != indexIdentifier {
            try? await database.setMetadata(EmbeddingIndex.metadataKey, value: indexIdentifier)
        }

        // Folder sources are ranked before anything counts what they miss,
        // so the backfill sees each one's budget, not its whole size.
        if !request.embeddingModel.isEmpty {
            await refreshEmbeddingBudgets(now: passStartedAt)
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
                switch await processGraphExtraction(job) {
                case .finished:
                    break
                case .yielded:
                    rerunRequested = true
                case .paused:
                    return
                }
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
                case .yielded:
                    // The jobs still in this pass run now; the next pass picks
                    // up the yielded job, and anything queued meanwhile, with
                    // the yielded job last.
                    rerunRequested = true
                case .paused:
                    return
                case .outputDimensionChanged(let dimension):
                    // Every job of this pass would write under the old
                    // identifier. The next pass starts over under the new one.
                    await learnOutputDimension(dimension, embeddingModel: request.embeddingModel)
                    outputDimensionChangesInDrain += 1
                    rerunRequested = outputDimensionChangesInDrain <= 2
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

    /// Compares the installed embedding model with the one the stored vectors
    /// came from (`EmbeddingIndex.modelDigestMetadataPrefix`). Vectors of two
    /// versions of a model are not comparable, so when the digest changed
    /// the old ones are deleted, and the backfill of this pass embeds every
    /// chunk again. Keyword search is not affected.
    ///
    /// An index with no recorded digest keeps its vectors and records the
    /// installed one: that is the first pass after an upgrade from a version
    /// that did not record it, or a new index. Without a reply from the
    /// provider nothing changes.
    ///
    /// The new digest is recorded only after the last old vector is gone, so
    /// an interrupted deletion goes on in the next pass and a finished one is
    /// never repeated. Returns false when this pass must not embed anything.
    private func dropVectorsOfAnotherModelVersion(_ request: DrainRequest) async -> Bool {
        let model = EmbeddingModelConfiguration.canonicalName(of: request.embeddingModel)
        guard let digest = await request.provider.modelDigests()?[model] else { return true }
        let key = EmbeddingIndex.modelDigestMetadataPrefix + model
        do {
            let recorded = try await database.metadata(key)
            guard recorded != digest else { return true }
            if recorded != nil {
                var deletedCount = 0
                while true {
                    guard !Task.isCancelled else { return false }
                    let deleted = try await database.deleteEmbeddings(
                        madeBy: request.embeddingModel,
                        limit: configuration.staleVectorDeletionPageSize
                    )
                    guard !deleted.isEmpty else { break }
                    for (sourceID, count) in deleted {
                        embeddedChunkCountBySource[sourceID, default: 0] -= count
                        deletedCount += count
                    }
                    await Task.yield()
                }
                logger.notice(
                    "Embedding model version changed: deleted \(deletedCount, privacy: .public) vectors of the earlier version; every chunk is embedded again"
                )
            }
            try await database.setMetadata(key, value: digest)
            return true
        } catch {
            // Embedding now could mix two versions. The next pass tries again.
            logger.error("Could not check the embedding model version against the stored vectors")
            return false
        }
    }

    /// The identifier vectors are written under: the configured one, or the
    /// one for the output size last seen from this model if that differed.
    private func currentIndexIdentifier(embeddingModel: String) async -> String {
        let model = EmbeddingModelConfiguration.canonicalName(of: embeddingModel)
        if !model.isEmpty, learnedOutputDimensions[model] == nil,
           let stored = try? await database.metadata(EmbeddingIndex.outputDimensionMetadataKey),
           let separator = stored.lastIndex(of: "|"),
           stored[..<separator] == model,
           let dimension = Int(stored[stored.index(after: separator)...]) {
            learnedOutputDimensions[model] = dimension
        }
        return EmbeddingIndex.identifier(embeddingModel: embeddingModel, outputDimension: learnedOutputDimensions[model])
    }

    /// While vectors are written under a learned output size, one small
    /// request per pass checks that the model still has that size, so the
    /// expected model coming back is noticed even when nothing else needs
    /// embedding. Costs nothing in the normal case: no size was learned.
    private func recheckLearnedOutputDimension(_ request: DrainRequest) async {
        let model = EmbeddingModelConfiguration.canonicalName(of: request.embeddingModel)
        _ = await currentIndexIdentifier(embeddingModel: request.embeddingModel)
        guard let learned = learnedOutputDimensions[model],
              let output = try? await request.provider.embeddingsOnce(model: request.embeddingModel, input: [Self.modelCheckInput]),
              let dimension = output.first?.values.count, dimension > 0, dimension != learned else { return }
        await learnOutputDimension(dimension, embeddingModel: request.embeddingModel)
    }

    private func learnOutputDimension(_ dimension: Int, embeddingModel: String) async {
        let model = EmbeddingModelConfiguration.canonicalName(of: embeddingModel)
        let expected = EmbeddingModelConfiguration.resolve(embeddingModel).dimensions.nativeCount ?? dimension
        // The expected size again: nothing to remember, nothing to re-check.
        learnedOutputDimensions[model] = dimension == expected ? nil : dimension
        try? await database.setMetadata(
            EmbeddingIndex.outputDimensionMetadataKey,
            value: dimension == expected ? "" : "\(model)|\(dimension)"
        )
        // Counts only.
        logger.notice(
            "Embedding model output size changed: dimensions \(dimension, privacy: .public), configuration expects \(expected, privacy: .public); vectors are stored under an identifier for this size and older ones are re-embedded"
        )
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
            indexIdentifier: indexIdentifier,
            inputConfiguration: EmbeddingModelConfiguration.resolve(embeddingModel),
            batchSize: max(1, min(configuration.embeddingBatchSize, learnedEmbeddingBatchSize ?? .max))
        )
        guard await sourceExists(run.job.sourceID) else {
            await cancelForMissingSource(run.job)
            return .finished
        }
        run.job.state = .processing
        run.job.attempts += 1
        run.job.detail = "Embedding chunks in batches of \(run.batchSize)."
        run.job.updatedAt = now()
        guard await checkpoint(run.job) else { return .finished }
        // A commit since the pass began may have changed a folder's ranking.
        // A folder is embedded only in its ranked, budgeted order: without a
        // ranking it waits rather than being embedded uncapped.
        if await isBudgetedSource(run.job.sourceID) {
            await refreshEmbeddingBudgets(now: now())
            guard (try? await database.hasEmbeddingBudget(sourceID: run.job.sourceID)) == true else {
                logger.error("Embedding job deferred: folder source has no embedding ranking")
                return await fail(run, stop: EmbeddingStop(
                    failure: EmbeddingAttemptFailure(kind: .storage, description: "The folder's embedding order could not be computed."),
                    stopsEmbeddingPass: false
                ))
            }
        }

        var cursor: EmbeddingWorkItem?
        var batchesSinceYieldCheck = 0
        while true {
            guard !Task.isCancelled else { return await pause(run) }

            let batch: [EmbeddingWorkItem]
            do {
                batch = try await database.chunksMissingEmbedding(
                    sourceID: run.job.sourceID,
                    indexIdentifier: indexIdentifier,
                    afterChunkID: cursor?.chunkID,
                    afterPosition: cursor?.priorityPosition,
                    limit: run.batchSize,
                    now: now()
                )
            } catch {
                return await fail(run, stop: EmbeddingStop(
                    failure: EmbeddingAttemptFailure(kind: .storage, description: error.localizedDescription),
                    stopsEmbeddingPass: false
                ))
            }
            guard let lastItem = batch.last else { break }

            let batchSizeBefore = run.batchSize
            switch await embed(batch, policy: firstTryPolicy, isSplitPart: false, run: &run) {
            case .done:
                // Every chunk of the batch is now stored or set aside.
                cursor = lastItem
                if run.timedOutChunkWasSetAside {
                    // One chunk was the reason for the timeouts, not the size
                    // of the batch.
                    run.batchSize = batchSizeBefore
                    run.timedOutChunkWasSetAside = false
                }
                if run.batchSize < configuration.embeddingBatchSize {
                    learnedEmbeddingBatchSize = run.batchSize
                }
                batchesSinceYieldCheck += 1
                if batchesSinceYieldCheck >= configuration.batchesBeforeYield {
                    batchesSinceYieldCheck = 0
                    if await otherIndexWorkIsOpen(besides: run.job) { return await yield(run) }
                }
            case .paused:
                return await pause(run)
            case .outputDimensionChanged(let dimension):
                return await pauseForOutputDimension(dimension, run: run)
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
        policy: EmbeddingAttemptPolicy,
        isSplitPart: Bool,
        run: inout EmbeddingRun
    ) async -> EmbeddingRangeResult {
        switch await store(items, policy: policy, run: &run) {
        case .stored:
            return .done
        case .paused:
            return .paused
        case .outputDimensionChanged(let dimension):
            return .outputDimensionChanged(dimension)
        case .failed(let failure):
            if let stop = EmbeddingStop(endingJobAfter: failure) { return .stopped(stop) }
            guard items.count > 1 else {
                return await setAsideIfModelWorks(items[0], run: &run)
            }
            if failure.kind == .timedOut {
                if !isSplitPart {
                    // A timeout is either this batch (too much for the
                    // machine, or one input the runner hangs on) or Ollama
                    // itself hanging. One small request tells them apart
                    // before any chunk is tried on its own.
                    switch await vectors(for: [Self.modelCheckInput], policy: oncePolicy, run: &run) {
                    case .paused:
                        return .paused
                    case .failed(let checkFailure):
                        return .stopped(EmbeddingStop(failure: checkFailure, stopsEmbeddingPass: true))
                    case .vectors:
                        break
                    }
                }
                // The split is sticky: the batches after this one start at
                // the size about to be tried, not at the size that timed out.
                run.batchSize = min(run.batchSize, max(1, items.count / 2))
            }
            let middle = items.count / 2
            for half in [Array(items[..<middle]), Array(items[middle...])] {
                guard !Task.isCancelled else { return .paused }
                let result = await embed(half, policy: splitPartPolicy, isSplitPart: true, run: &run)
                guard case .done = result else { return result }
            }
            return .done
        }
    }

    private var firstTryPolicy: EmbeddingAttemptPolicy {
        EmbeddingAttemptPolicy(
            attempts: configuration.maximumEmbeddingAttempts,
            timeoutAttempts: configuration.maximumTimeoutAttempts
        )
    }

    /// The whole batch was already retried, so its parts get fewer attempts,
    /// and a part that times out is not waited out twice.
    private var splitPartPolicy: EmbeddingAttemptPolicy {
        EmbeddingAttemptPolicy(attempts: configuration.maximumBisectionAttempts, timeoutAttempts: 1)
    }

    private var oncePolicy: EmbeddingAttemptPolicy {
        EmbeddingAttemptPolicy(attempts: 1, timeoutAttempts: 1)
    }

    private func isBudgetedSource(_ sourceID: UUID) async -> Bool {
        guard let kind = (try? await database.source(id: sourceID))?.kind,
              let sourceKind = SourceConnectorKind(rawValue: kind) else { return false }
        return EmbeddingBudget.budgetedKinds.contains(sourceKind)
    }

    /// Ranks the folder sources against the shared budget. A failure is
    /// logged (counts only); the folder jobs then wait for a ranking.
    private func refreshEmbeddingBudgets(now date: Date) async {
        do {
            _ = try await database.refreshEmbeddingBudgets(
                chunkLimit: configuration.folderEmbeddingChunkLimit,
                now: date
            )
        } catch {
            logger.error("Embedding budget ranking failed; folder sources wait for the next pass")
        }
    }

    /// Whether index work other than this job could run now: any open graph
    /// job, an open embedding job of another source that is not waiting out a
    /// cooldown, or a source whose cooldown has ended (the next pass re-queues
    /// it). Another embedding job of the same source would only do this job's
    /// work, so it is no reason to step aside.
    ///
    /// With `countingOwnSourceEmbedding` (a graph job), the embedding job of
    /// the job's own source counts too, so a long extraction does not hold up
    /// the semantic index of the source it is reading.
    private func otherIndexWorkIsOpen(besides job: IndexingJob, countingOwnSourceEmbedding: Bool = false) async -> Bool {
        let checkedAt = now()
        if sourceRetryNotBefore.contains(where: { $0.key != job.sourceID && $0.value <= checkedAt }) {
            return true
        }
        var sourcesToIgnore = Set(sourceRetryNotBefore.keys)
        if !countingOwnSourceEmbedding { sourcesToIgnore.insert(job.sourceID) }
        let openJobCount = try? await database.openIndexingJobCount(
            excluding: job.id,
            ignoringEmbeddingJobsOf: sourcesToIgnore
        )
        return (openJobCount ?? 0) > 0
    }

    /// Steps aside for other open index work. The job stays open with a fresh
    /// `updated_at`, so the next pass runs it after everything else.
    private func yield(_ run: EmbeddingRun) async -> EmbeddingJobOutcome {
        var job = run.job
        job.state = .pending
        // Stepping aside is not a try: the count stays at the tries that
        // started or retried the work.
        job.attempts = max(0, job.attempts - 1)
        job.detail = "Embedded \(run.embeddedCount) chunks, then made way for other index work; continues in the next pass."
        job.updatedAt = now()
        _ = await checkpoint(job)
        return .yielded
    }

    /// One chunk failed on its own. A crashed or broken model fails every
    /// chunk the same way, so the chunk is only blamed after the model has
    /// embedded a fixed harmless input and then failed this chunk once more.
    private func setAsideIfModelWorks(
        _ item: EmbeddingWorkItem,
        run: inout EmbeddingRun
    ) async -> EmbeddingRangeResult {
        switch await vectors(for: [Self.modelCheckInput], policy: firstTryPolicy, run: &run) {
        case .paused:
            return .paused
        case .failed(let failure):
            // The model cannot embed anything right now. No chunk is to blame
            // and every other source would fail the same way.
            return .stopped(EmbeddingStop(failure: failure, stopsEmbeddingPass: true))
        case .vectors:
            break
        }

        switch await store([item], policy: oncePolicy, run: &run) {
        case .stored:
            return .done
        case .paused:
            return .paused
        case .outputDimensionChanged(let dimension):
            return .outputDimensionChanged(dimension)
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
            if failure.kind == .timedOut { run.timedOutChunkWasSetAside = true }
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
        policy: EmbeddingAttemptPolicy,
        run: inout EmbeddingRun
    ) async -> EmbeddingStoreResult {
        let vectors: [InferenceEmbedding]
        // Each chunk is embedded with the model's document prefix and a
        // one-line header (title, date, kind of source).
        let inputs = items.map(run.inputConfiguration.documentInput(for:))
        switch await self.vectors(for: inputs, policy: policy, run: &run) {
        case .vectors(let received): vectors = received
        case .paused: return .paused
        case .failed(let failure): return .failed(failure)
        }
        // A model whose output size is not the one the identifier names is
        // not the model the identifier describes: nothing is stored under it.
        let outputDimension = vectors.first?.values.count ?? 0
        if EmbeddingIndex.identifier(embeddingModel: run.embeddingModel, outputDimension: outputDimension) != run.indexIdentifier {
            return .outputDimensionChanged(outputDimension)
        }
        do {
            let storedCount = try await database.saveEmbeddings(
                zip(items, vectors).map { item, vector in
                    StoredEmbedding(
                        chunkID: item.chunkID,
                        vector: run.inputConfiguration.storedVector(from: vector.values),
                        indexIdentifier: run.indexIdentifier,
                        updatedAt: now()
                    )
                }
            )
            run.embeddedCount += storedCount
            embeddedChunkCountBySource[run.job.sourceID, default: 0] += storedCount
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
        policy: EmbeddingAttemptPolicy,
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
                // An output with no direction (all zeros) or a non-finite
                // component would be stored as a vector that matches nothing
                // or everything alike. It counts as a failed input, so the
                // batch is split until the input stands alone and is set
                // aside, and the model check catches a model that does this
                // for every input.
                let outputDimension = vectors[0].values.count
                guard vectors.allSatisfy({
                    $0.values.count == outputDimension && run.inputConfiguration.usableStoredVector(from: $0.values) != nil
                }) else {
                    throw UnusableEmbeddingOutput()
                }
                try Task.checkCancellation()
                return .vectors(vectors)
            } catch {
                let kind = EmbeddingFailure(error)
                if kind == .cancelled || Task.isCancelled { return .paused }
                failedAttempts += 1
                let attemptLimit = kind == .timedOut
                    ? min(policy.attempts, policy.timeoutAttempts)
                    : policy.attempts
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
    private static let modelCheckInput = "MacBrain embedding model check"

    /// Extracts graph facts for the job's chunks one page at a time: each page
    /// is loaded, extracted and saved in its own transaction, and the job's
    /// progress is saved with it, so memory stays at one page and a pause, a
    /// yield or a crash resumes after the last saved page. Every few pages
    /// the job steps aside if other index work is open.
    private func processGraphExtraction(_ queuedJob: IndexingJob) async -> GraphJobOutcome {
        var job = queuedJob
        guard await sourceExists(job.sourceID) else {
            await cancelForMissingSource(job)
            return .finished
        }
        job.state = .processing
        job.attempts += 1
        job.detail = "Processing local index work."
        job.updatedAt = now()
        guard await checkpoint(job) else { return .finished }

        let pageSize = max(1, configuration.graphExtractionPageSize)
        var pagesSinceYieldCheck = 0
        do {
            while job.processedChunkCount < job.chunkIDs.count {
                try Task.checkCancellation()
                let start = max(0, job.processedChunkCount)
                let end = min(job.chunkIDs.count, start + pageSize)
                // Deterministic evidence is extracted synchronously inside this durable background
                // job. A local chat model may enrich ambiguous text in a later job pass; it is
                // deliberately never invoked from search or the UI interaction path.
                let chunks = try await database.chunks(ids: Array(job.chunkIDs[start..<end]))
                let mutation = DeterministicGraphExtractor().extract(from: chunks)
                var progressed = job
                progressed.processedChunkCount = end
                progressed.detail = "Graph facts saved for \(end) of \(job.chunkIDs.count) chunks."
                progressed.updatedAt = now()
                try await database.save(graph: mutation, recordingProgressOf: progressed)
                job = progressed
                await Task.yield()

                pagesSinceYieldCheck += 1
                if job.processedChunkCount < job.chunkIDs.count,
                   pagesSinceYieldCheck >= configuration.graphPagesBeforeYield {
                    pagesSinceYieldCheck = 0
                    if await otherIndexWorkIsOpen(besides: job, countingOwnSourceEmbedding: true) {
                        job.state = .pending
                        job.attempts = max(0, job.attempts - 1)
                        job.detail = "Graph facts saved for \(job.processedChunkCount) of \(job.chunkIDs.count) chunks, then made way for other index work; continues in the next pass."
                        job.updatedAt = now()
                        _ = await checkpoint(job)
                        return .yielded
                    }
                }
            }
            try Task.checkCancellation()
            job.detail = "Graph facts saved for \(job.chunkIDs.count) chunks."
            job.state = .completed
        } catch is CancellationError {
            // The app is quitting. Nothing re-queues a cancelled job, so it
            // stays open and the next pass resumes after the last saved page.
            job.state = .pending
            job.detail = "Paused after \(job.processedChunkCount) of \(job.chunkIDs.count) chunks; resumes on the next pass."
        } catch {
            job.state = .failed
            job.detail = "Local index work failed: \(error.localizedDescription)"
        }
        job.updatedAt = now()
        _ = await checkpoint(job)
        return job.state == .pending ? .paused : .finished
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

    /// The model's output size no longer matches the identifier this job
    /// writes under. Nothing of the batch was stored; the job stays open and
    /// the next pass runs it under the identifier for the new size.
    private func pauseForOutputDimension(_ dimension: Int, run: EmbeddingRun) async -> EmbeddingJobOutcome {
        var job = run.job
        job.state = .pending
        job.attempts = max(0, job.attempts - 1)
        job.detail = "The embedding model's output size changed after \(run.embeddedCount) chunks; continues under a new index."
        job.updatedAt = now()
        _ = await checkpoint(job)
        return .outputDimensionChanged(dimension)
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
    /// Stepped aside for other open index work; still has chunks to embed.
    case yielded
    case paused
    /// The model returned outputs of this size, which the identifier the
    /// pass writes under does not name.
    case outputDimensionChanged(Int)
    case failed(stopsEmbeddingPass: Bool)
}

/// The state of one embedding job while it runs.
private struct EmbeddingRun {
    var job: IndexingJob
    let provider: any InferenceProvider
    let embeddingModel: String
    let indexIdentifier: String
    let inputConfiguration: EmbeddingModelConfiguration
    /// Chunks per request. Halved when a batch times out and its parts do not.
    var batchSize: Int
    var embeddedCount = 0
    var skippedCount = 0
    var skippedInARow = 0
    var timedOutChunkWasSetAside = false
}

private enum GraphJobOutcome {
    case finished
    /// Stepped aside for other open index work; the next pass continues it.
    case yielded
    /// Cancelled; the job stays open.
    case paused
}

/// How often one request is tried before it counts as failed.
private struct EmbeddingAttemptPolicy {
    let attempts: Int
    /// A timeout already took the whole request timeout, so it gets fewer.
    let timeoutAttempts: Int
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
    case outputDimensionChanged(Int)
    case failed(EmbeddingAttemptFailure)
}

private enum EmbeddingRangeResult {
    /// Every chunk of the range is stored or set aside.
    case done
    case paused
    case outputDimensionChanged(Int)
    case stopped(EmbeddingStop)
}

private struct IncompleteEmbeddingBatch: LocalizedError {
    var errorDescription: String? { "The local embedding model returned incomplete results." }
}

private struct UnusableEmbeddingOutput: LocalizedError {
    var errorDescription: String? { "The local embedding model returned an output with no direction or a non-finite value." }
}

/// What an embed failure means for the retry policy.
private enum EmbeddingFailure: Equatable {
    case cancelled
    /// No connection: Ollama is not running. Retry with backoff; if it
    /// persists, every other source would fail the same way.
    case unreachable
    /// Ollama took the request and did not answer in time. Retry once; then
    /// the fixed model check decides between a hung Ollama (stop the pass)
    /// and this batch (split it, and make later batches smaller).
    case timedOut
    /// 404: the embedding model is not installed. Retrying cannot help.
    case modelUnavailable
    /// Another 4xx: Ollama refused this request. Retrying cannot help; the
    /// batch is split to find the input it refuses.
    case rejected
    /// 5xx (typically a crashed runner: `EOF`, `connection reset by peer`),
    /// or an unreadable or incomplete response. Retry with backoff, then
    /// split the batch.
    case serverFault
    /// The model answered, but an output has no direction (all zeros) or a
    /// non-finite component. Asking again gives the same answer, so the batch
    /// is split to find the input.
    case unusableOutput
    /// The local database could not read or store the batch. Not the model's
    /// doing, so other sources are still tried.
    case storage
    case unknown

    init(_ error: Error) {
        if error is CancellationError {
            self = .cancelled
        } else if error is IncompleteEmbeddingBatch {
            self = .serverFault
        } else if error is UnusableEmbeddingOutput {
            self = .unusableOutput
        } else if let clientError = error as? OllamaClientError {
            switch clientError {
            case .cancelled: self = .cancelled
            case .connection: self = .unreachable
            case .timedOut: self = .timedOut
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
        case .unreachable, .timedOut, .serverFault, .unknown: true
        case .cancelled, .modelUnavailable, .rejected, .unusableOutput, .storage: false
        }
    }

    /// Whether this failure alone shows that no source can be embedded now.
    /// Everything else is settled by `setAsideIfModelWorks`.
    var stopsEmbeddingPass: Bool {
        switch self {
        case .unreachable, .modelUnavailable: true
        case .cancelled, .timedOut, .rejected, .serverFault, .unusableOutput, .storage, .unknown: false
        }
    }

    var logLabel: String {
        switch self {
        case .cancelled: "cancelled"
        case .unreachable: "unreachable"
        case .timedOut: "timed-out"
        case .modelUnavailable: "model-unavailable"
        case .rejected: "rejected"
        case .serverFault: "server-fault"
        case .unusableOutput: "unusable-output"
        case .storage: "storage"
        case .unknown: "other"
        }
    }
}
