import Foundation
import os
import Testing
@testable import NotchBrain

/// Reproduces the measured embedding failures on synthetic data: one huge
/// `/api/embed` request per sync, several sources at once, failed jobs that
/// were never retried, and vectors lost when a re-sync replaced chunks.
struct EmbeddingBackfillTests {
    private static let model = "test-embed"

    @Test(.timeLimit(.minutes(1)))
    func largeJobIsEmbeddedInBatchesOfThirtyTwo() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 100)
        let chunkIDs = try await fixture.database.chunksMissingEmbedding(
            sourceID: sourceID,
            indexIdentifier: Self.model,
            limit: 1_000
        ).map(\.chunkID)
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider()

        await coordinator.enqueue(sourceID: sourceID, changedChunkIDs: chunkIDs)
        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await provider.log.batchSizes == [32, 32, 32, 4])
        #expect(await provider.log.maximumInFlight == 1)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 100, liveChunkCount: 100))
        let jobs = try await fixture.database.indexingJobs(sourceID: sourceID)
        #expect(jobs.count == 2)
        #expect(jobs.allSatisfy { $0.state == .completed })
    }

    @Test(.timeLimit(.minutes(1)))
    func runnerCrashIsRetriedWithExponentialBackoff() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 40)
        let delays = DelayLog()
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { await delays.record($0) }
        )
        // The two failure shapes measured on a real machine: Ollama's runner
        // dropping the request, then Ollama itself briefly unreachable.
        let provider = ScriptedEmbeddingProvider { call, _ in
            if call == 1 {
                throw OllamaClientError.server(
                    status: 500,
                    message: "do embedding request: Post \"http://127.0.0.1:61465/v1/embeddings\": EOF"
                )
            }
            if call == 2 { throw OllamaClientError.connection("connection reset by peer") }
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await delays.delays == [.seconds(2), .seconds(4)])
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
        let job = try #require(try await fixture.embeddingJobs(sourceID).first)
        #expect(job.state == .completed)
        #expect(job.attempts == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func exhaustedAttemptsFailTheJobKeepProgressAndTheNextLaunchFinishesIt() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 70)
        let delays = DelayLog()
        let firstLaunch = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { await delays.record($0) }
        )
        let crashingProvider = ScriptedEmbeddingProvider { call, _ in
            if call > 1 { throw OllamaClientError.connection("could not reach Ollama") }
        }

        await firstLaunch.processPending(using: crashingProvider, embeddingModel: Self.model)

        // Five attempts on the second batch, backing off 2, 4, 8, 16 seconds.
        #expect(await crashingProvider.log.batchSizes == [32, 32, 32, 32, 32, 32])
        #expect(await delays.delays == [.seconds(2), .seconds(4), .seconds(8), .seconds(16)])
        let failedJob = try #require(try await fixture.embeddingJobs(sourceID).first)
        #expect(failedJob.state == .failed)
        // The first batch was stored before the failure and survives it.
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 32, liveChunkCount: 70))

        // The same process leaves the failed source alone until its cooldown ends.
        let healthyProvider = ScriptedEmbeddingProvider()
        await firstLaunch.processPending(using: healthyProvider, embeddingModel: Self.model)
        #expect(await healthyProvider.log.batchSizes.isEmpty)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.failed])

        // A relaunch runs the backfill: the failed job is re-opened and only
        // the chunks that are still missing are embedded.
        let nextLaunch = IndexingJobCoordinator(database: fixture.database)
        await nextLaunch.processPending(using: healthyProvider, embeddingModel: Self.model)

        #expect(await healthyProvider.log.batchSizes == [32, 6])
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
    }

    @Test(.timeLimit(.minutes(1)))
    func failedSourceIsRetriedInTheSameProcessOnceItsCooldownEnds() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 10)
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.maximumEmbeddingAttempts = 2
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: configuration,
            sleep: { _ in },
            now: { clock.withLock { $0 } }
        )
        let unreachable = ScriptedEmbeddingProvider { _, _ in
            throw OllamaClientError.connection("could not reach Ollama")
        }
        let failedAt = clock.withLock { $0 }
        let retryAt = await coordinator.processPending(using: unreachable, embeddingModel: Self.model)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.failed])
        // The pass reports when the cooldown ends, so its caller can schedule
        // the retry instead of waiting for a sync to happen.
        #expect(retryAt == failedAt.addingTimeInterval(240))

        let healthy = ScriptedEmbeddingProvider()
        clock.withLock { $0 = $0.addingTimeInterval(239) }
        #expect(await coordinator.processPending(using: healthy, embeddingModel: Self.model) == retryAt)
        #expect(await healthy.log.batchSizes.isEmpty)

        clock.withLock { $0 = $0.addingTimeInterval(2) }
        #expect(await coordinator.processPending(using: healthy, embeddingModel: Self.model) == nil)
        #expect(await healthy.log.batchSizes == [10])
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
    }

    @Test(.timeLimit(.minutes(1)))
    func resyncThatReplacesChunksIsReembeddedByTheBackfill() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 5)
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider()
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)

        // Nothing missing: the pass is one count, no embed request, no new job.
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(await provider.log.batchSizes == [5])
        #expect(try await fixture.embeddingJobs(sourceID).count == 1)

        // A re-sync replaces the document: its chunks get new IDs and the old
        // vectors are deleted with the old chunks. No job is enqueued here.
        try await fixture.replaceChunks(of: sourceID, chunkCount: 7)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 7))

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await provider.log.batchSizes == [5, 7])
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 7, liveChunkCount: 7))
        #expect(try await fixture.embeddingJobs(sourceID).allSatisfy { $0.state == .completed })
    }

    @Test(.timeLimit(.minutes(1)))
    func vectorsWithAStaleIndexIdentifierAreReembedded() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 6)
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider()
        await coordinator.processPending(using: provider, embeddingModel: "old-embed")
        #expect(try await fixture.coverage(sourceID, model: "old-embed")?.missingChunkCount == 0)
        #expect(try await fixture.coverage(sourceID, model: "new-embed")?.embeddedChunkCount == 0)

        await coordinator.processPending(using: provider, embeddingModel: "new-embed")

        #expect(await provider.log.batchSizes == [6, 6])
        #expect(try await fixture.coverage(sourceID, model: "new-embed")?.missingChunkCount == 0)
        #expect(try await fixture.coverage(sourceID, model: "old-embed")?.embeddedChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func concurrentPassesForSeveralSourcesShareOneSerialDrain() async throws {
        let fixture = try EmbeddingFixture()
        var sourceIDs: [UUID] = []
        for _ in 0..<4 {
            sourceIDs.append(try await fixture.seedSource(chunkCount: 40))
        }
        let coordinator = IndexingJobCoordinator(database: fixture.database)
        let provider = ScriptedEmbeddingProvider { _, _ in
            try await Task.sleep(for: .milliseconds(3))
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    await coordinator.processPending(using: provider, embeddingModel: Self.model)
                }
            }
        }
        await coordinator.waitUntilIdle()

        #expect(await provider.log.maximumInFlight == 1)
        #expect(await provider.log.batchSizes.allSatisfy { $0 <= 32 })
        #expect(await provider.log.batchSizes.reduce(0, +) == 160)
        for sourceID in sourceIDs {
            #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func onePoisonChunkCostsOnlyItselfAndTheJobCompletes() async throws {
        let fixture = try EmbeddingFixture()
        let poisonedSourceID = try await fixture.seedSource(chunkCount: 80, poisonedChunkIndexes: [17])
        let healthySourceID = try await fixture.seedSource(chunkCount: 10)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in }
        )
        let provider = ScriptedEmbeddingProvider.failingOn(EmbeddingFixture.poisonMarker) {
            OllamaClientError.server(status: 500, message: "runner process no longer running")
        }

        let retryAt = await coordinator.processPending(using: provider, embeddingModel: Self.model)

        // Exactly the one chunk is missing, and it is reported as set aside.
        #expect(try await fixture.coverage(poisonedSourceID) == EmbeddingCoverage(
            embeddedChunkCount: 79,
            liveChunkCount: 80,
            skippedChunkCount: 1
        ))
        #expect(try await fixture.embeddingJobs(poisonedSourceID).map(\.state) == [.completed])
        #expect(try await fixture.coverage(healthySourceID)?.missingChunkCount == 0)
        // Nothing failed, so nothing waits on a cooldown.
        #expect(retryAt == nil)
        // The batch was split until the poison chunk stood alone.
        let poisonRequests = await provider.log.requests(containing: EmbeddingFixture.poisonMarker)
        #expect(poisonRequests.last?.count == 1)

        // Later passes leave the chunk alone: no request, no new job.
        let requestCount = await provider.log.batchSizes.count
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: provider, embeddingModel: Self.model)
        #expect(await provider.log.batchSizes.count == requestCount)
        #expect(try await fixture.embeddingJobs(poisonedSourceID).count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func twoPoisonChunksDoNotStarveASourceQueuedLater() async throws {
        let fixture = try EmbeddingFixture()
        let poisonedSourceID = try await fixture.seedSource(chunkCount: 80, poisonedChunkIndexes: [3, 41])
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in },
            now: { clock.withLock { $0 } }
        )
        // A 4xx: the model refuses this input every time, with no retry.
        let provider = ScriptedEmbeddingProvider.failingOn(EmbeddingFixture.poisonMarker) {
            OllamaClientError.server(status: 400, message: "invalid input")
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(try await fixture.coverage(poisonedSourceID) == EmbeddingCoverage(
            embeddedChunkCount: 78,
            liveChunkCount: 80,
            skippedChunkCount: 2
        ))
        #expect(try await fixture.embeddingJobs(poisonedSourceID).map(\.state) == [.completed])

        // A source that is queued later is embedded on the next pass, and the
        // two chunks are not sent again on the way.
        let laterSourceID = try await fixture.seedSource(chunkCount: 12)
        let poisonRequestCount = await provider.log.requests(containing: EmbeddingFixture.poisonMarker).count
        clock.withLock { $0 = $0.addingTimeInterval(241) }
        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(try await fixture.coverage(laterSourceID) == EmbeddingCoverage(embeddedChunkCount: 12, liveChunkCount: 12))
        #expect(await provider.log.requests(containing: EmbeddingFixture.poisonMarker).count == poisonRequestCount)
        #expect(try await fixture.coverage(poisonedSourceID)?.skippedChunkCount == 2)

        // The same holds after a relaunch, which has no cooldown in memory.
        let relaunchedSourceID = try await fixture.seedSource(chunkCount: 5)
        await IndexingJobCoordinator(database: fixture.database, configuration: .init(), now: { clock.withLock { $0 } })
            .processPending(using: provider, embeddingModel: Self.model)
        #expect(try await fixture.coverage(relaunchedSourceID)?.missingChunkCount == 0)
        #expect(await provider.log.requests(containing: EmbeddingFixture.poisonMarker).count == poisonRequestCount)
    }

    @Test(.timeLimit(.minutes(1)))
    func chunkSetAsideIsRetriedOnlyAfterItsRetryTimeWhichDoubles() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 5, poisonedChunkIndexes: [2])
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let modelIsFixed = OSAllocatedUnfairLock(initialState: false)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in },
            now: { clock.withLock { $0 } }
        )
        let provider = ScriptedEmbeddingProvider { _, input in
            guard !modelIsFixed.withLock({ $0 }) else { return }
            if input.contains(where: { $0.contains(EmbeddingFixture.poisonMarker) }) {
                throw OllamaClientError.server(status: 400, message: "invalid input")
            }
        }
        func poisonRequestCount() async -> Int {
            await provider.log.requests(containing: EmbeddingFixture.poisonMarker).count
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        let afterFirstPass = await poisonRequestCount()
        #expect(try await fixture.coverage(sourceID)?.skippedChunkCount == 1)

        // Not before one hour.
        clock.withLock { $0 = $0.addingTimeInterval(3_599) }
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(await poisonRequestCount() == afterFirstPass)

        // After one hour it is tried again, alone, and set aside for two hours.
        clock.withLock { $0 = $0.addingTimeInterval(2) }
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        let afterSecondFailure = await poisonRequestCount()
        #expect(afterSecondFailure > afterFirstPass)
        #expect(await provider.log.requests(containing: EmbeddingFixture.poisonMarker).allSatisfy { $0.count <= 5 })
        clock.withLock { $0 = $0.addingTimeInterval(3_601) }
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(await poisonRequestCount() == afterSecondFailure)

        // Once the model can embed it, the marker goes and coverage is complete.
        modelIsFixed.withLock { $0 = true }
        clock.withLock { $0 = $0.addingTimeInterval(3_600) }
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 5, liveChunkCount: 5))
        #expect(try await fixture.embeddingJobs(sourceID).allSatisfy { $0.state == .completed })
    }

    @Test(.timeLimit(.minutes(1)))
    func chunkSetAsideIsClearedWhenItsDocumentChangesOrTheIdentifierChanges() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 4, poisonedChunkIndexes: [1])
        let coordinator = IndexingJobCoordinator(database: fixture.database, configuration: .init(), sleep: { _ in })
        let provider = ScriptedEmbeddingProvider.failingOn(EmbeddingFixture.poisonMarker) {
            OllamaClientError.server(status: 400, message: "invalid input")
        }
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(try await fixture.coverage(sourceID)?.skippedChunkCount == 1)

        // Another identifier starts clean: the chunk is tried again at once.
        let otherModelProvider = ScriptedEmbeddingProvider()
        await coordinator.processPending(using: otherModelProvider, embeddingModel: "other-embed")
        #expect(try await fixture.coverage(sourceID, model: "other-embed") == EmbeddingCoverage(embeddedChunkCount: 4, liveChunkCount: 4))

        // A re-sync that changes the document replaces its chunk rows, and the
        // marker goes with the old row.
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(try await fixture.coverage(sourceID)?.skippedChunkCount == 1)
        try await fixture.replaceChunks(of: sourceID, chunkCount: 4)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 4))
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 4, liveChunkCount: 4))
    }

    @Test(.timeLimit(.minutes(1)))
    func modelThatFailsEveryInputStopsThePassAndBlamesNoChunk() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 40)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in }
        )
        // Ollama answers, but its runner fails whatever it is given.
        let provider = ScriptedEmbeddingProvider { _, _ in
            throw OllamaClientError.server(status: 500, message: "runner process no longer running")
        }

        let retryAt = await coordinator.processPending(using: provider, embeddingModel: Self.model)

        // Five attempts on the batch, two on each half down to one chunk, then
        // five on the fixed model check. Twenty requests, not one per chunk.
        #expect(await provider.log.batchSizes == [32, 32, 32, 32, 32, 16, 16, 8, 8, 4, 4, 2, 2, 1, 1, 1, 1, 1, 1, 1])
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 40))
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.failed])
        #expect(retryAt != nil)

        // All embedding work waits: a second source is not even started.
        let secondSourceID = try await fixture.seedSource(chunkCount: 3)
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(await provider.log.batchSizes.count == 20)
        #expect(try await fixture.embeddingJobs(secondSourceID).isEmpty)

        // When the model works again nothing was set aside by mistake.
        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: ScriptedEmbeddingProvider(), embeddingModel: Self.model)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 40, liveChunkCount: 40))
        #expect(try await fixture.coverage(secondSourceID)?.missingChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func runOfChunksSetAsideEndsThatJobButNotThePass() async throws {
        let fixture = try EmbeddingFixture()
        let rejectedSourceID = try await fixture.seedSource(chunkCount: 6, textTag: "REJECTED-SOURCE")
        let healthySourceID = try await fixture.seedSource(chunkCount: 5)
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.maximumSkippedChunksInARow = 3
        let coordinator = IndexingJobCoordinator(database: fixture.database, configuration: configuration, sleep: { _ in })
        // The model check passes, but every chunk of one source is refused.
        let provider = ScriptedEmbeddingProvider.failingOn("REJECTED-SOURCE") {
            OllamaClientError.server(status: 400, message: "invalid input")
        }

        let retryAt = await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(try await fixture.coverage(rejectedSourceID) == EmbeddingCoverage(
            embeddedChunkCount: 0,
            liveChunkCount: 6,
            skippedChunkCount: 3
        ))
        #expect(try await fixture.embeddingJobs(rejectedSourceID).map(\.state) == [.failed])
        #expect(retryAt != nil)
        // Whichever job ran first, the other source was embedded in this pass.
        #expect(try await fixture.coverage(healthySourceID) == EmbeddingCoverage(embeddedChunkCount: 5, liveChunkCount: 5))
    }

    @Test(.timeLimit(.minutes(1)))
    func batchThatTimesOutIsSplitAndLaterBatchesStaySmaller() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 100)
        let delays = DelayLog()
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { await delays.record($0) }
        )
        // A machine that cannot embed 32 chunks inside the request timeout,
        // but can embed 16.
        let provider = ScriptedEmbeddingProvider { _, input in
            if input.count > 16 { throw OllamaClientError.timedOut }
        }

        let retryAt = await coordinator.processPending(using: provider, embeddingModel: Self.model)

        // Two attempts at 32, the model check, then the batch as two halves,
        // and every batch after it at 16.
        #expect(await provider.log.batchSizes == [32, 32, 1, 16, 16, 16, 16, 16, 16, 4])
        #expect(await delays.delays == [.seconds(2)])
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 100, liveChunkCount: 100))
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
        #expect(retryAt == nil)

        // The next job in this process starts at the size that worked.
        let nextSourceID = try await fixture.seedSource(chunkCount: 40)
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(await provider.log.batchSizes.suffix(3) == [16, 16, 8])
        #expect(try await fixture.coverage(nextSourceID)?.missingChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func chunkThatTimesOutAloneIsSetAsideAndTheRestEmbedAtFullSize() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 40, poisonedChunkIndexes: [7])
        let coordinator = IndexingJobCoordinator(database: fixture.database, configuration: .init(), sleep: { _ in })
        // The runner hangs on one input. Everything else, including the model
        // check, is answered.
        let provider = ScriptedEmbeddingProvider.failingOn(EmbeddingFixture.poisonMarker) {
            OllamaClientError.timedOut
        }

        let retryAt = await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(
            embeddedChunkCount: 39,
            liveChunkCount: 40,
            skippedChunkCount: 1
        ))
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
        #expect(retryAt == nil)
        // A whole batch that times out is waited out twice, a part of it once,
        // and the lone chunk once more after the model check.
        let poisonRequests = await provider.log.requests(containing: EmbeddingFixture.poisonMarker)
        #expect(poisonRequests.count(where: { $0.count == poisonRequests[0].count }) == 2)
        #expect(poisonRequests.count(where: { $0.count == 1 }) <= 3)

        // One chunk was the cause, not the batch size: the next job is not
        // slowed down to single chunks.
        let nextSourceID = try await fixture.seedSource(chunkCount: 32)
        await coordinator.processPending(using: provider, embeddingModel: Self.model)
        #expect(await provider.log.batchSizes.last == 32)
        #expect(try await fixture.coverage(nextSourceID)?.missingChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func ollamaThatHangsStopsThePassAndBlamesNoChunk() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 40)
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in },
            now: { clock.withLock { $0 } }
        )
        let hung = ScriptedEmbeddingProvider { _, _ in throw OllamaClientError.timedOut }

        let retryAt = await coordinator.processPending(using: hung, embeddingModel: Self.model)

        // Two attempts on the batch and one model check: three requests, no
        // split, nothing set aside.
        #expect(await hung.log.batchSizes == [32, 32, 1])
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 40))
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.failed])
        #expect(retryAt == clock.withLock { $0 }.addingTimeInterval(240))

        // All embedding work waits for the cooldown.
        let secondSourceID = try await fixture.seedSource(chunkCount: 3)
        await coordinator.processPending(using: hung, embeddingModel: Self.model)
        #expect(await hung.log.batchSizes.count == 3)

        // When Ollama answers again, batches are full size: a hang taught
        // nothing about what the machine can embed.
        let healthy = ScriptedEmbeddingProvider()
        clock.withLock { $0 = $0.addingTimeInterval(241) }
        await coordinator.processPending(using: healthy, embeddingModel: Self.model)
        #expect(await healthy.log.batchSizes.sorted() == [3, 8, 32])
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
        #expect(try await fixture.coverage(secondSourceID)?.missingChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func longJobStepsAsideSoALaterSmallJobCompletesFirst() async throws {
        let fixture = try EmbeddingFixture()
        let largeSourceID = try await fixture.seedSource(chunkCount: 200, textTag: "LARGE")
        let smallSourceID = try await fixture.seedSource(chunkCount: 5, textTag: "SMALL")
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.batchesBeforeYield = 2
        let coordinator = IndexingJobCoordinator(database: fixture.database, configuration: configuration)
        // The large source was synced first, the small one after it.
        await coordinator.enqueue(sourceID: largeSourceID, changedChunkIDs: [UUID()])
        try await Task.sleep(for: .milliseconds(5))
        await coordinator.enqueue(sourceID: smallSourceID, changedChunkIDs: [UUID()])
        let provider = ScriptedEmbeddingProvider()

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        // Two batches of the large job, then the small job, then the rest of
        // the large job without another stop (nothing else is open by then).
        // The chunk text is the last line of what is embedded (the header line comes first).
        let order = await provider.log.requests.compactMap {
            $0.first?.split(separator: "\n").last?.split(separator: " ").first.map(String.init)
        }
        #expect(order == ["LARGE", "LARGE", "SMALL", "LARGE", "LARGE", "LARGE", "LARGE", "LARGE"])
        let largeJob = try #require(try await fixture.embeddingJobs(largeSourceID).first)
        let smallJob = try #require(try await fixture.embeddingJobs(smallSourceID).first)
        #expect(largeJob.state == .completed)
        #expect(smallJob.state == .completed)
        #expect(smallJob.updatedAt < largeJob.updatedAt)
        // Stepping aside is not counted as a try.
        #expect(largeJob.attempts == 1)
        #expect(try await fixture.coverage(largeSourceID) == EmbeddingCoverage(embeddedChunkCount: 200, liveChunkCount: 200))
        // Graph jobs do not wait for the large job either: all are done.
        let allJobs = try await fixture.database.indexingJobs(sourceID: largeSourceID)
            + fixture.database.indexingJobs(sourceID: smallSourceID)
        #expect(allJobs.count == 4)
        #expect(allJobs.allSatisfy { $0.state == .completed })
    }

    @Test(.timeLimit(.minutes(1)))
    func sourceThatFailedRunsAfterSourcesThatHaveNotBeenTried() async throws {
        let fixture = try EmbeddingFixture()
        let failedSourceID = try await fixture.seedSource(chunkCount: 5, textTag: "FAILED-FIRST")
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.maximumEmbeddingAttempts = 1
        let firstLaunch = IndexingJobCoordinator(database: fixture.database, configuration: configuration, sleep: { _ in })
        await firstLaunch.processPending(
            using: ScriptedEmbeddingProvider { _, _ in throw OllamaClientError.connection("could not reach Ollama") },
            embeddingModel: Self.model
        )
        #expect(try await fixture.embeddingJobs(failedSourceID).map(\.state) == [.failed])

        // Queued later, by a sync (an open job) and by the backfill (no job yet).
        let syncedSourceID = try await fixture.seedSource(chunkCount: 5, textTag: "SYNCED-LATER")
        await firstLaunch.enqueue(sourceID: syncedSourceID, changedChunkIDs: [UUID()])
        _ = try await fixture.seedSource(chunkCount: 5, textTag: "BACKFILLED-LATER")

        let provider = ScriptedEmbeddingProvider()
        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: provider, embeddingModel: Self.model)

        // The chunk text is the last line of what is embedded (the header line comes first).
        let order = await provider.log.requests.compactMap {
            $0.first?.split(separator: "\n").last?.split(separator: " ").first.map(String.init)
        }
        #expect(order == ["SYNCED-LATER", "BACKFILLED-LATER", "FAILED-FIRST"])
    }

    @Test(.timeLimit(.minutes(1)))
    func graphJobInterruptedByQuitReturnsToPendingAndResumes() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 2)
        let chunkIDs = try await fixture.database.chunksMissingEmbedding(
            sourceID: sourceID,
            indexIdentifier: Self.model,
            limit: 10
        ).map(\.chunkID)
        try await fixture.database.save(job: IndexingJob(sourceID: sourceID, kind: .graphExtraction, chunkIDs: chunkIDs))
        // The clock is read once when the pass starts and next when the graph
        // job is marked as processing. Cancelling there is the quit that lands
        // after the pass's own cancellation check and before the job's.
        let clockReads = OSAllocatedUnfairLock(initialState: 0)
        let interrupted = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            now: {
                if clockReads.withLock({ $0 += 1; return $0 }) == 2 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return .now
            }
        )

        // No embedding model: only the graph job runs.
        await interrupted.processPending(using: ScriptedEmbeddingProvider(), embeddingModel: "")

        let graphJobs = { try await fixture.database.indexingJobs(sourceID: sourceID).filter { $0.kind == .graphExtraction } }
        #expect(try await graphJobs().map(\.state) == [.pending])

        await IndexingJobCoordinator(database: fixture.database)
            .processPending(using: ScriptedEmbeddingProvider(), embeddingModel: "")
        #expect(try await graphJobs().map(\.state) == [.completed])
    }

    @Test(.timeLimit(.minutes(1)))
    func missingModelFailsWithoutRetriesAndStopsThePass() async throws {
        let fixture = try EmbeddingFixture()
        let firstSourceID = try await fixture.seedSource(chunkCount: 3)
        let secondSourceID = try await fixture.seedSource(chunkCount: 3)
        let delays = DelayLog()
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { await delays.record($0) }
        )
        let provider = ScriptedEmbeddingProvider { _, _ in
            throw OllamaClientError.server(status: 404, message: "model \"test-embed\" not found")
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(await provider.log.batchSizes == [3])
        #expect(await delays.delays.isEmpty)
        let states = try await fixture.embeddingJobs(firstSourceID).map(\.state)
            + fixture.embeddingJobs(secondSourceID).map(\.state)
        #expect(states.sorted { $0.rawValue < $1.rawValue } == [.failed, .pending])
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationLeavesTheJobOpenInsteadOfFailingIt() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 40)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in throw CancellationError() }
        )
        let provider = ScriptedEmbeddingProvider { call, _ in
            if call == 2 { throw OllamaClientError.connection("connection reset by peer") }
        }

        await coordinator.processPending(using: provider, embeddingModel: Self.model)

        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.pending])
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 32, liveChunkCount: 40))

        let resumed = IndexingJobCoordinator(database: fixture.database)
        await resumed.processPending(using: ScriptedEmbeddingProvider(), embeddingModel: Self.model)
        #expect(try await fixture.embeddingJobs(sourceID).map(\.state) == [.completed])
        #expect(try await fixture.coverage(sourceID)?.missingChunkCount == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func chunkRemovedWhileItsBatchWasEmbeddingIsSkippedNotFailed() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 4)
        let items = try await fixture.database.chunksMissingEmbedding(
            sourceID: sourceID,
            indexIdentifier: Self.model,
            limit: 10
        )
        try await fixture.database.remove(chunkID: items[0].chunkID)

        let stored = try await fixture.database.saveEmbeddings(items.map {
            StoredEmbedding(
                chunkID: $0.chunkID,
                vector: [0.6, 0.8],
                indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: Self.model)
            )
        })

        #expect(stored == 3)
        #expect(try await fixture.coverage(sourceID) == EmbeddingCoverage(embeddedChunkCount: 3, liveChunkCount: 3))
    }
}

/// The wiring that keeps coverage from eroding: source health reports it, and
/// every path that commits a generation is followed by an indexing pass.
struct EmbeddingCoverageWiringTests {
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func sourceHealthReportsEmbeddingCoverageCounts() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(3)
        _ = try await fixture.coordinator.sync(id: record.id)

        let before = await fixture.repository.sourceHealth(embeddingModel: "test-embed")
        #expect(before[record.id]?.embeddingCoverage == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 3))
        // The committed, verified health row is unaffected by coverage.
        #expect(await fixture.repository.sourceHealth()[record.id]?.embeddingCoverage == nil)

        await fixture.coordinator.processQueuedIndexing(using: ScriptedEmbeddingProvider(), embeddingModel: "test-embed")

        let after = await fixture.repository.sourceHealth(embeddingModel: "test-embed")
        #expect(after[record.id]?.embeddingCoverage == EmbeddingCoverage(embeddedChunkCount: 3, liveChunkCount: 3))
        #expect(after[record.id]?.embeddingCoverage?.isComplete == true)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func launchBackfillsChunksThatEarlierRunsLeftWithoutVectors() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(4)
        // An earlier run committed the source but its embedding job failed.
        _ = try await fixture.coordinator.sync(id: record.id)
        for var job in try await fixture.database.indexingJobs(sourceID: record.id) where job.kind == .embedding {
            job.state = .failed
            job.attempts = 1
            try await fixture.database.save(job: job)
        }

        let store = fixture.makeStore()
        await store.startAutomaticRefreshAndWait()
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 4)
        await store.stopAutomaticRefreshAndWait()

        let embeddingJobs = try await fixture.database.indexingJobs(sourceID: record.id).filter { $0.kind == .embedding }
        #expect(embeddingJobs.map(\.state) == [.completed])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func manualSyncIsFollowedByAnIndexingPass() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(2)
        let store = fixture.makeStore()
        await store.reload()

        store.sync(record)
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 2)

        // The next sync changes every note, which replaces their chunks.
        await fixture.connector.setNoteCount(5, revision: "edited")
        store.sync(record)
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 5)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func scheduledRefreshIsFollowedByAnIndexingPass() async throws {
        let fixture = try await StoreFixture()
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(2)
        _ = try await fixture.coordinator.sync(id: record.id)
        let store = fixture.makeStore()
        await store.reload()

        // The five-minute scheduler loop reaches the store only through its
        // refresh events, so deliver the event a completed refresh produces.
        await store.handleRefreshEvent(.succeeded(record.id, 2))
        try await fixture.waitForCompleteCoverage(in: store, sourceID: record.id, expectedChunks: 2)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func endOfAFailureCooldownStartsARetryPassWithNoSyncEvent() async throws {
        // The job coordinator's clock is the real one plus every wait the
        // store has been asked to sit out, so a wait of 240 seconds takes none.
        let waitedOut = OSAllocatedUnfairLock(initialState: TimeInterval(0))
        var configuration = IndexingJobCoordinator.Configuration()
        configuration.maximumEmbeddingAttempts = 1
        let provider = ScriptedEmbeddingProvider { call, _ in
            if call == 1 { throw OllamaClientError.connection("could not reach Ollama") }
        }
        let fixture = try await StoreFixture(
            provider: provider,
            jobConfiguration: configuration,
            now: { Date.now.addingTimeInterval(waitedOut.withLock { $0 }) }
        )
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(3)
        _ = try await fixture.coordinator.sync(id: record.id)
        let store = fixture.makeStore()
        let waits = OSAllocatedUnfairLock(initialState: [Duration]())
        store.indexingRetrySleep = { duration in
            waits.withLock { $0.append(duration) }
            waitedOut.withLock { $0 += duration.timeInterval }
        }
        await store.reload()

        // One refresh event, whose pass fails. Nothing else is delivered.
        await store.handleRefreshEvent(.succeeded(record.id, 3))
        while store.indexHealthBySourceID[record.id]?.embeddingCoverage?.isComplete != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        await store.waitForBackgroundIndexing()

        // The store waited out the 240-second cooldown once, then embedded.
        let recordedWaits = waits.withLock { $0 }
        #expect(recordedWaits.count == 1)
        #expect(recordedWaits.allSatisfy { $0 > .seconds(200) && $0 <= .seconds(241) })
        #expect(await provider.log.batchSizes == [3, 3])
        let embeddingJobs = try await fixture.database.indexingJobs(sourceID: record.id).filter { $0.kind == .embedding }
        #expect(embeddingJobs.map(\.state) == [.completed])
    }

    /// At 560,000 chunks one coverage count takes a quarter of a second on the
    /// database that chat retrieval also uses. Refresh cycles during a long
    /// pass must not queue up counts for its end, and showing progress must
    /// not count at all.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func refreshCyclesAndProgressDuringALongPassAddNoCoverageCounts() async throws {
        let gate = RequestGate()
        let provider = ScriptedEmbeddingProvider { call, _ in await gate.wait(forRequest: call) }
        let fixture = try await StoreFixture(provider: provider)
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(40)
        _ = try await fixture.coordinator.sync(id: record.id)
        let store = fixture.makeStore()
        store.embeddingProgressRefreshInterval = .milliseconds(10)
        await store.reload()

        // A refresh cycle starts the pass, whose first request is held.
        await store.handleRefreshEvent(.succeeded(record.id, 40))
        try await gate.waitUntilRequestArrives(1)
        // Five more cycles complete while the pass is still running. Each
        // reloads the store once, which is the count an explicit reload makes.
        for _ in 0..<5 {
            await store.handleRefreshEvent(.succeeded(record.id, 40))
        }
        let countsBeforeProgress = await fixture.database.embeddingCoverageQueryCount

        // Progress moves on the job coordinator's counters, with no count.
        await gate.open(request: 1)
        try await gate.waitUntilRequestArrives(2)
        while store.indexHealthBySourceID[record.id]?.embeddingCoverage
            != EmbeddingCoverage(embeddedChunkCount: 32, liveChunkCount: 40) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await fixture.database.embeddingCoverageQueryCount == countsBeforeProgress)

        // The pass ends with exactly one count, not one per cycle that passed.
        await gate.open(request: 2)
        await store.waitForBackgroundIndexing()
        #expect(await fixture.database.embeddingCoverageQueryCount == countsBeforeProgress + 1)
        #expect(await provider.log.batchSizes == [32, 8])
        #expect(store.indexHealthBySourceID[record.id]?.embeddingCoverage
            == EmbeddingCoverage(embeddedChunkCount: 40, liveChunkCount: 40))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func embeddingProgressUpdatesDuringAPassWithoutHoldingTheSyncState() async throws {
        let gate = RequestGate()
        let provider = ScriptedEmbeddingProvider { call, _ in await gate.wait(forRequest: call) }
        let fixture = try await StoreFixture(provider: provider)
        let record = try await fixture.coordinator.create(kind: .appleNotes, displayName: "Notes", configuration: .init())
        await fixture.connector.setNoteCount(40)
        let store = fixture.makeStore()
        store.embeddingProgressRefreshInterval = .milliseconds(20)
        await store.reload()

        store.sync(record)
        // The first embed request is held. The sync itself is over: the source
        // is ready, can be synced again, and embedding shows as its own state.
        try await gate.waitUntilRequestArrives(1)
        while store.isSyncing(record) || store.records.first?.status != .ready
            || store.indexHealthBySourceID[record.id]?.embeddingCoverage
                != EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 40) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.records.first?.status == .ready)
        #expect(store.isBuildingSemanticIndex)

        // Let the first batch through and hold the second. Nothing reloads the
        // store from here, so only the progress updates can move the counts.
        await gate.open(request: 1)
        try await gate.waitUntilRequestArrives(2)
        while store.indexHealthBySourceID[record.id]?.embeddingCoverage
            != EmbeddingCoverage(embeddedChunkCount: 32, liveChunkCount: 40) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.isBuildingSemanticIndex)
        #expect(!store.isSyncing(record))

        await gate.open(request: 2)
        await store.waitForBackgroundIndexing()
        #expect(!store.isBuildingSemanticIndex)
        #expect(store.indexHealthBySourceID[record.id]?.embeddingCoverage
            == EmbeddingCoverage(embeddedChunkCount: 40, liveChunkCount: 40))
    }
}

struct EmbeddingIndexMigrationTests {
    @Test
    func migrationFourteenAddsTheBackfillIndexes() async throws {
        let fixture = try EmbeddingFixture()
        try await fixture.database.migrate()

        #expect(await fixture.database.schemaVersion >= 14)
        let output = try runProcess(
            "/usr/bin/sqlite3",
            ["-readonly", fixture.databaseURL.path, "SELECT name FROM sqlite_master WHERE type = 'index' ORDER BY name;"]
        )
        #expect(output.contains("embeddings_identifier_chunk_index"))
        #expect(output.contains("chunks_live_source_index"))
        #expect(output.contains("documents_deleted_index"))
    }

    @Test(.timeLimit(.minutes(1)))
    func populatedVersionThirteenDatabaseUpgradesInPlace() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-embedding-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        let sourceID = UUID()
        let conversationID = UUID()
        var chunkIDs: [UUID] = []

        // A populated index: six chunks, four of them embedded, and the jobs an
        // earlier build left behind.
        do {
            let database = try NotchBrainDatabase(url: databaseURL)
            try await database.save(source: StoredSource(id: sourceID, kind: "folder", displayName: "Fixture"))
            let document = StoredDocument(
                sourceID: sourceID,
                externalID: "notes.md",
                title: "Notes",
                text: "Synthetic upgrade fixture",
                sourceLabel: "Fixture"
            )
            let chunks = (0..<6).map { index in
                StoredChunk(
                    documentID: document.id,
                    sourceID: sourceID,
                    text: "Synthetic passage \(index)",
                    startOffset: index,
                    endOffset: index + 1
                )
            }
            chunkIDs = chunks.map(\.id)
            try await database.replace(
                document: document,
                chunks: chunks,
                embeddings: chunks.prefix(4).map {
                    StoredEmbedding(chunkID: $0.id, vector: [0.6, 0.8], indexIdentifier: "test-embed")
                }
            )
            try await database.save(job: IndexingJob(
                sourceID: sourceID,
                kind: .embedding,
                state: .failed,
                chunkIDs: chunkIDs,
                attempts: 1
            ))
            try await database.save(job: IndexingJob(sourceID: sourceID, kind: .graphExtraction, state: .completed))
        }

        // Take the schema back to version 13. Migrations 14 and 23 only add
        // indexes and a table, so those are dropped. Migration 15 replaced the
        // keyword index and added a column and two indexes, so the version 13
        // single-column keyword index is put back and the rest removed.
        // Migration 25 rebuilt the vector table, so the version 13 table is
        // put back with four JSON vectors stored under the bare model name.
        _ = try runProcess("/usr/bin/sqlite3", [databaseURL.path, """
            DROP TABLE embeddings;
            DROP TABLE embedding_revisions;
            CREATE TABLE embeddings (chunk_id TEXT PRIMARY KEY NOT NULL REFERENCES chunks(id) ON DELETE CASCADE, vector BLOB NOT NULL, index_identifier TEXT NOT NULL, updated_at REAL NOT NULL);
            INSERT INTO embeddings SELECT id, CAST('[0.6,0.8]' AS BLOB), 'test-embed', 0 FROM chunks ORDER BY id LIMIT 4;
            DROP INDEX chunks_live_source_index;
            DROP INDEX documents_deleted_index;
            DROP TABLE embedding_failures;
            DROP TABLE chunks_fts;
            CREATE VIRTUAL TABLE chunks_fts USING fts5(chunk_id UNINDEXED, normalized_text);
            CREATE INDEX chunks_fts_content_chunk_id_index ON chunks_fts_content(c0);
            INSERT INTO chunks_fts(chunk_id, normalized_text)
                SELECT c.id, lower(d.title || ' ' || CAST(d.metadata AS TEXT) || ' ' || c.text)
                FROM chunks c JOIN documents d ON d.id = c.document_id;
            DROP INDEX documents_chunker_version_index;
            DROP INDEX chunks_source_chunk_index;
            ALTER TABLE documents DROP COLUMN chunker_version;
            ALTER TABLE messages DROP COLUMN grounding_chunk_ids;
            INSERT INTO conversations(id, title, greeting, created_at, updated_at) VALUES ('\(conversationID.uuidString)', 'Earlier', 'Hello', 0, 0);
            INSERT INTO messages(id, conversation_id, role, text, created_at, grounding_source_ids) VALUES ('\(UUID().uuidString)', '\(conversationID.uuidString)', 'assistant', 'Grounded [S1]', 1, CAST('["S1"]' AS BLOB));
            DELETE FROM schema_migrations WHERE version > 13;
            PRAGMA user_version = 13;
            """])
        let addedByLaterMigrations = """
            SELECT COUNT(*) FROM sqlite_master WHERE name IN
                ('embeddings_identifier_chunk_index', 'chunks_live_source_index', 'documents_deleted_index',
                 'documents_chunker_version_index', 'chunks_source_chunk_index', 'embedding_failures');
            SELECT COUNT(*) FROM pragma_table_info('documents') WHERE name = 'chunker_version';
            SELECT COUNT(*) FROM pragma_table_info('chunks_fts') WHERE name IN ('title', 'body', 'meta');
            """
        let before = try runProcess("/usr/bin/sqlite3", ["-readonly", databaseURL.path, "PRAGMA user_version;" + addedByLaterMigrations])
        #expect(before.split(separator: "\n").map(String.init) == ["13", "0", "0", "0"])

        let database = try NotchBrainDatabase(url: databaseURL)
        try await database.migrate()

        // Migrations 14, 15, 23, 24, 25, 28, 29 and 30 all ran, in that order, and
        // left their indexes, columns, keyword index and tables behind.
        #expect(await database.schemaVersion == NotchBrainDatabase.currentSchemaVersion)
        #expect(NotchBrainDatabase.currentSchemaVersion == 30)
        let after = try runProcess("/usr/bin/sqlite3", ["-readonly", databaseURL.path, """
            SELECT group_concat(version, ',') FROM (SELECT version FROM schema_migrations WHERE version > 13 ORDER BY applied_at, version);
            """ + addedByLaterMigrations])
        #expect(after.split(separator: "\n").map(String.init) == ["14,15,23,24,25,28,29,30", "6", "1", "3"])
        // Migration 28: a message stored before chunk IDs were recorded reads
        // back with none and keeps its citation IDs.
        let messages = try await database.messages(conversationID: conversationID)
        #expect(messages.map(\.groundingSourceIDs) == [["S1"]])
        #expect(messages.map(\.groundingChunkIDs) == [[]])
        // Migration 24's fingerprint table and migration 25's vector tables
        // live side by side.
        let tables = try runProcess("/usr/bin/sqlite3", ["-readonly", databaseURL.path, """
            SELECT group_concat(name, ',') FROM (SELECT name FROM sqlite_master
            WHERE name IN ('source_file_fingerprints', 'embeddings', 'embedding_revisions', 'embeddings_identifier_source_index',
                           'embeddings_revision_after_insert', 'embeddings_revision_after_update', 'embeddings_revision_after_delete')
            ORDER BY name);
            """])
        #expect(tables.trimmingCharacters(in: .whitespacesAndNewlines) == "embedding_revisions,embeddings,embeddings_identifier_source_index,embeddings_revision_after_delete,embeddings_revision_after_insert,embeddings_revision_after_update,source_file_fingerprints")

        // Keyword search works on the rebuilt index, including by a word form
        // only the new stemming index matches.
        #expect(try await database.searchChunks(matching: "Synthetic", limit: 10).count == 6)
        #expect(try await database.searchChunks(matching: "passages", limit: 10).count == 6)

        // Every row is still there and the new queries read it.
        #expect(try await database.documents(sourceID: sourceID).count == 1)
        #expect(try await database.chunks(ids: chunkIDs).count == 6)
        let jobs = try await database.indexingJobs(sourceID: sourceID)
        #expect(Set(jobs.map(\.state)) == [.failed, .completed])
        // The four old vectors were JSON under the bare model name: migration
        // 25 removed them, and every chunk waits for a vector in the new format.
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed")
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 0, liveChunkCount: 6))

        // And the upgraded database does the work the new build expects of it:
        // the failed job is re-opened, a chunk can be set aside, the rest embed.
        let missing = try await database.chunksMissingEmbedding(sourceID: sourceID, indexIdentifier: identifier, limit: 10)
        #expect(Set(missing.map(\.chunkID)) == Set(chunkIDs))
        #expect(try await database.recordEmbeddingFailure(
            chunkID: missing[0].chunkID,
            indexIdentifier: identifier,
            category: "rejected",
            initialRetryDelay: 3_600,
            maximumRetryDelay: 86_400
        ) == 1)
        #expect(try await database.queueEmbeddingBackfill(indexIdentifier: identifier) == [sourceID: 5])
        await IndexingJobCoordinator(database: database)
            .processPending(using: ScriptedEmbeddingProvider(), embeddingModel: "test-embed")
        #expect(try await database.embeddingCoverage(indexIdentifier: identifier)[sourceID]
            == EmbeddingCoverage(embeddedChunkCount: 5, liveChunkCount: 6, skippedChunkCount: 1))
        #expect(try await database.indexingJobs(sourceID: sourceID).allSatisfy { $0.state == .completed })
    }
}

struct IndexDiagnosticsScriptTests {
    @Test(.timeLimit(.minutes(1)))
    func diagnosticsPrintCountsAndNeverContent() async throws {
        let fixture = try EmbeddingFixture()
        let embeddedSourceID = try await fixture.seedSource(chunkCount: 5)
        _ = try await fixture.seedSource(chunkCount: 7)
        let coordinator = IndexingJobCoordinator(
            database: fixture.database,
            configuration: .init(),
            sleep: { _ in }
        )
        // First source embeds, then Ollama becomes unreachable for the second.
        let provider = ScriptedEmbeddingProvider { call, _ in
            if call > 1 { throw OllamaClientError.connection("could not reach Ollama") }
        }
        await coordinator.processPending(using: provider, embeddingModel: "test-embed")
        let identifier = EmbeddingIndex.currentIdentifier(embeddingModel: "test-embed")
        let embedded = try #require(try await fixture.database.embeddingCoverage(indexIdentifier: identifier).values.map(\.embeddedChunkCount).max())

        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/index-diagnostics.sh")
        let output = try runProcess(
            "/bin/bash",
            // No --identifier: the script reads the one the pass recorded.
            [script.path, "--db", fixture.databaseURL.path]
        )

        #expect(embedded == 5 || embedded == 7)
        // The fixture's connection is open, so its write-ahead log is in use.
        #expect(output.contains("open mode:                read-only (using the write-ahead log that is present)"))
        #expect(output.contains("current index identifier: \(identifier)"))
        #expect(output.contains("ollama unreachable"))
        // Overall coverage: 5 or 7 of the 12 live chunks.
        #expect(output.contains(String(format: "%.1f%%", 100.0 * Double(embedded) / 12.0)))
        // Nothing a user wrote may appear: chunk text, titles, source names, paths.
        #expect(!output.contains(EmbeddingFixture.contentMarker))
        #expect(!output.contains(EmbeddingFixture.titleMarker))
        #expect(!output.contains(EmbeddingFixture.sourceNameMarker))
        #expect(!output.contains(EmbeddingFixture.externalIDMarker))
        #expect(output.contains(String(embeddedSourceID.uuidString.prefix(8))))
        #expect(!output.contains(embeddedSourceID.uuidString))
    }

    /// The app is not running: there is no write-ahead log. The script must
    /// read the one file as it is, without creating anything beside it or
    /// anywhere else, even when it could.
    @Test(.timeLimit(.minutes(1)))
    func diagnosticsReadADatabaseAtRestWithoutCreatingOrCopyingAnything() async throws {
        let fixture = try EmbeddingFixture()
        let sourceID = try await fixture.seedSource(chunkCount: 6, poisonedChunkIndexes: [4])
        await IndexingJobCoordinator(database: fixture.database, configuration: .init(), sleep: { _ in })
            .processPending(
                using: ScriptedEmbeddingProvider.failingOn(EmbeddingFixture.poisonMarker) {
                    OllamaClientError.server(status: 400, message: "invalid input")
                },
                embeddingModel: "test-embed"
            )
        #expect(try await fixture.coverage(sourceID)?.skippedChunkCount == 1)

        // A database at rest is the main file alone, with everything
        // checkpointed into it. The folder name has a space, like the app's.
        _ = try runProcess("/usr/bin/sqlite3", [fixture.databaseURL.path, "PRAGMA wal_checkpoint(TRUNCATE);"])
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-diagnostics-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("Application Support", isDirectory: true)
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let databaseAtRest = folder.appendingPathComponent("macbrain.sqlite")
        try FileManager.default.copyItem(at: fixture.databaseURL, to: databaseAtRest)
        let bytesBefore = try Data(contentsOf: databaseAtRest)

        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/index-diagnostics.sh")
        let output = try runProcess(
            "/bin/bash",
            [script.path, "--db", databaseAtRest.path],
            environment: ["TMPDIR": scratch.path]
        )

        #expect(output.contains("open mode:                read-only, immutable (no write-ahead log present)"))
        #expect(output.contains(String(format: "%.1f%%", 100.0 * 5.0 / 6.0)))
        #expect(output.contains("Chunks set aside"))
        #expect(output.contains("rejected"))
        #expect(!output.contains(EmbeddingFixture.contentMarker))
        #expect(!output.contains(EmbeddingFixture.poisonMarker))
        // No -wal, -shm or journal appeared, the file is byte-for-byte the
        // same, and nothing was written to the temporary directory.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["macbrain.sqlite"])
        #expect(try Data(contentsOf: databaseAtRest) == bytesBefore)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)

        // A write-ahead log with no shared-memory file would have to be
        // recovered by creating one. The script refuses instead.
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: databaseAtRest.path + "-wal"))
        #expect(throws: ProcessFailure.self) {
            _ = try runProcess("/bin/bash", [script.path, "--db", databaseAtRest.path, "--identifier", "test-embed"])
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            == ["macbrain.sqlite", "macbrain.sqlite-wal"])
    }
}

// MARK: - Fixtures

private struct EmbeddingFixture {
    static let poisonMarker = "POISON-CHUNK"
    static let contentMarker = "PRIVATE-BODY-MARKER"
    static let titleMarker = "PRIVATE-TITLE-MARKER"
    static let sourceNameMarker = "PRIVATE-SOURCE-NAME-MARKER"
    static let externalIDMarker = "PRIVATE-PATH-MARKER"

    let databaseURL: URL
    let database: NotchBrainDatabase

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-embedding-backfill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databaseURL = directory.appendingPathComponent("macbrain.sqlite")
        database = try NotchBrainDatabase(url: databaseURL)
    }

    /// `textTag` is the first word of every chunk's text, so a test can tell
    /// which source a request was for. `poisonedChunkIndexes` get the poison
    /// marker instead.
    func seedSource(
        chunkCount: Int,
        poisonedChunkIndexes: Set<Int> = [],
        textTag: String = EmbeddingFixture.contentMarker
    ) async throws -> UUID {
        let sourceID = UUID()
        try await database.save(
            source: StoredSource(id: sourceID, kind: "folder", displayName: Self.sourceNameMarker)
        )
        try await replaceChunks(
            of: sourceID,
            chunkCount: chunkCount,
            poisonedChunkIndexes: poisonedChunkIndexes,
            textTag: textTag
        )
        return sourceID
    }

    /// Replaces the source's single document the way a re-sync of a changed
    /// document does: new chunk rows, with the old chunks and their vectors gone.
    func replaceChunks(
        of sourceID: UUID,
        chunkCount: Int,
        poisonedChunkIndexes: Set<Int> = [],
        textTag: String = EmbeddingFixture.contentMarker
    ) async throws {
        let existing = try await database.documents(sourceID: sourceID).first
        let document = StoredDocument(
            id: existing?.id ?? UUID(),
            sourceID: sourceID,
            externalID: "\(Self.externalIDMarker)/notes.md",
            title: Self.titleMarker,
            text: "\(Self.contentMarker) revision \(UUID().uuidString)",
            sourceLabel: "Fixture"
        )
        let chunks = (0..<chunkCount).map { index in
            let marker = poisonedChunkIndexes.contains(index) ? Self.poisonMarker : textTag
            return StoredChunk(
                documentID: document.id,
                sourceID: sourceID,
                text: "\(marker) passage \(index)",
                startOffset: index,
                endOffset: index + 1
            )
        }
        try await database.replace(document: document, chunks: chunks, embeddings: [])
    }

    func coverage(_ sourceID: UUID, model: String = "test-embed") async throws -> EmbeddingCoverage? {
        try await database.embeddingCoverage(
            indexIdentifier: EmbeddingIndex.currentIdentifier(embeddingModel: model)
        )[sourceID]
    }

    func embeddingJobs(_ sourceID: UUID) async throws -> [IndexingJob] {
        try await database.indexingJobs(sourceID: sourceID).filter { $0.kind == .embedding }
    }
}

@MainActor
private struct StoreFixture {
    let database: NotchBrainDatabase
    let repository: LocalSourceRepository
    let coordinator: LocalSourceCoordinator
    let connector = AdjustableNotesConnector()
    let provider: ScriptedEmbeddingProvider

    init(
        provider: ScriptedEmbeddingProvider = ScriptedEmbeddingProvider(),
        jobConfiguration: IndexingJobCoordinator.Configuration = .init(),
        now: @escaping IndexingJobCoordinator.Clock = { .now }
    ) async throws {
        self.provider = provider
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-embedding-wiring-\(UUID().uuidString)", isDirectory: true)
        database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        coordinator = LocalSourceCoordinator(
            repository: repository,
            indexingJobs: IndexingJobCoordinator(
                database: database,
                configuration: jobConfiguration,
                sleep: { _ in },
                now: now
            ),
            connectors: [connector]
        )
    }

    func makeStore() -> SourceLibraryStore {
        let store = SourceLibraryStore(repository: repository, coordinator: coordinator, database: database)
        store.configureAutomaticIndexing(using: provider, selectedEmbeddingModel: { "test-embed" })
        return store
    }

    func waitForCompleteCoverage(
        in store: SourceLibraryStore,
        sourceID: UUID,
        expectedChunks: Int
    ) async throws {
        let expected = EmbeddingCoverage(embeddedChunkCount: expectedChunks, liveChunkCount: expectedChunks)
        while store.indexHealthBySourceID[sourceID]?.embeddingCoverage != expected {
            try await Task.sleep(for: .milliseconds(10))
            await store.reload()
        }
    }
}

private actor AdjustableNotesConnector: SourceConnector {
    nonisolated let kind = SourceConnectorKind.appleNotes
    private var noteCount = 0
    private var revision = "initial"

    func setNoteCount(_ count: Int, revision: String = "initial") {
        noteCount = count
        self.revision = revision
    }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        (0..<noteCount).map { index in
            ConnectorDocument(
                connectorID: record.id,
                externalID: "note-\(index)",
                title: "Note \(index)",
                text: "Synthetic note \(index), \(revision)",
                sourceLabel: "Apple Notes"
            )
        }
    }
}

private actor EmbeddingCallLog {
    private(set) var batchSizes: [Int] = []
    private(set) var requests: [[String]] = []
    private(set) var maximumInFlight = 0
    private var inFlight = 0

    func requests(containing marker: String) -> [[String]] {
        requests.filter { $0.contains { $0.contains(marker) } }
    }

    func begin(input: [String]) -> Int {
        batchSizes.append(input.count)
        requests.append(input)
        inFlight += 1
        maximumInFlight = max(maximumInFlight, inFlight)
        return batchSizes.count
    }

    func end() {
        inFlight -= 1
    }
}

private actor DelayLog {
    private(set) var delays: [Duration] = []

    func record(_ delay: Duration) {
        delays.append(delay)
    }
}

/// An embedding provider whose behaviour per request is scripted. `script`
/// receives the 1-based request number and the batch; throwing fails the request.
private struct ScriptedEmbeddingProvider: InferenceProvider {
    let log = EmbeddingCallLog()
    var script: @Sendable (_ call: Int, _ input: [String]) async throws -> Void = { _, _ in }

    init(script: @escaping @Sendable (_ call: Int, _ input: [String]) async throws -> Void = { _, _ in }) {
        self.script = script
    }

    func status() async -> InferenceProviderStatus { .ready(models: []) }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        let call = await log.begin(input: input)
        do {
            try await script(call, input)
        } catch {
            await log.end()
            throw error
        }
        await log.end()
        return input.map { _ in InferenceEmbedding(values: [0.6, 0.8]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    /// A model that fails every request whose input contains `marker`, and
    /// embeds everything else (including the coordinator's model check).
    static func failingOn(
        _ marker: String,
        with error: @escaping @Sendable () -> OllamaClientError
    ) -> ScriptedEmbeddingProvider {
        ScriptedEmbeddingProvider { _, input in
            if input.contains(where: { $0.contains(marker) }) { throw error() }
        }
    }
}

/// Holds embed requests until the test lets each one through.
private actor RequestGate {
    private var arrived = Set<Int>()
    private var opened = Set<Int>()
    private var waiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

    /// Called by the provider: returns once `open(request:)` was called for it.
    func wait(forRequest request: Int) async {
        arrived.insert(request)
        guard !opened.contains(request) else { return }
        await withCheckedContinuation { waiters[request, default: []].append($0) }
    }

    /// Polls, so a request that never comes ends at the test's time limit.
    nonisolated func waitUntilRequestArrives(_ request: Int) async throws {
        while await !hasArrived(request) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func hasArrived(_ request: Int) -> Bool {
        arrived.contains(request)
    }

    func open(request: Int) {
        opened.insert(request)
        waiters.removeValue(forKey: request)?.forEach { $0.resume() }
    }
}

private func runProcess(
    _ executable: String,
    _ arguments: [String],
    environment: [String: String] = [:]
) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if !environment.isEmpty {
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
    }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
        throw ProcessFailure(status: process.terminationStatus, output: text)
    }
    return text
}

private struct ProcessFailure: Error, CustomStringConvertible {
    let status: Int32
    let output: String
    var description: String { "exit \(status): \(output)" }
}
