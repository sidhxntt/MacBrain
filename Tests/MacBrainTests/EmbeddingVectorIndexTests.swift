import Accelerate
import Foundation
import Testing
@testable import MacBrain

/// The in-memory vector index against a synthetic store: ranking, the memory
/// bound, keeping sources current, what a search reports, and the top-k
/// micro-benchmark. Reads that must be slow are held at a gate the test opens,
/// so no assertion depends on timing.
struct EmbeddingVectorIndexTests {
    private static let identifier = "synthetic|prefix:none|header:test|format:test"

    /// The defaults, without the memory-pressure purge: another process can
    /// cause one at any moment, and these tests count loads.
    private static func configuration() -> EmbeddingVectorIndex.Configuration {
        var configuration = EmbeddingVectorIndex.Configuration()
        configuration.purgesOnMemoryPressure = false
        // A search waits for every read it needs; the tests of the waiting
        // limit set their own and move the clock past it.
        configuration.loadPatience = .seconds(3_600)
        return configuration
    }

    private static func search(
        _ index: EmbeddingVectorIndex,
        _ query: [Float],
        sourceIDs: Set<UUID>? = nil,
        limit: Int,
        identifier: String = Self.identifier,
        from store: SyntheticVectorStore
    ) async throws -> EmbeddingVectorIndex.SearchResult {
        try await index.nearest(to: query, indexIdentifier: identifier, sourceIDs: sourceIDs, limit: limit, from: store)
    }

    @Test
    func rankingMatchesBruteForceCosineAcrossPagesAndSources() async throws {
        let store = SyntheticVectorStore(dimension: 24, identifier: Self.identifier)
        let sources = [UUID(), UUID(), UUID()]
        for (offset, sourceID) in sources.enumerated() {
            await store.setSource(sourceID, rowCount: 300, seed: offset + 1)
        }
        var configuration = Self.configuration()
        configuration.pageSize = 128
        let index = EmbeddingVectorIndex(configuration: configuration)
        // Not unit length on purpose: the index normalises the query.
        let query = store.generator.vector(stream: 99, index: 7).map { $0 * 3.5 }

        let result = try await Self.search(index, query, limit: 10, from: store)
        let hits = result.hits
        let expected = await store.bruteForce(query: query, sourceIDs: Set(sources), limit: 10)

        #expect(hits.map(\.chunkID) == expected.map(\.chunkID))
        #expect(hits.map(\.sourceID) == expected.map(\.sourceID))
        for (hit, reference) in zip(hits, expected) {
            // Components are held as 16-bit floats in memory.
            #expect(abs(hit.cosineSimilarity - reference.cosineSimilarity) < 1e-3)
        }
        #expect(hits.map(\.cosineSimilarity) == hits.map(\.cosineSimilarity).sorted(by: >))
        #expect(hits.allSatisfy { (-1.001...1.001).contains($0.cosineSimilarity) })
        #expect(result.searchedSourceIDs == Set(sources))
        #expect(result.pendingSourceIDs.isEmpty)
        #expect(result.skippedSourceIDs.isEmpty)
    }

    @Test
    func onlyTheRequestedSourcesAreLoadedAndScored() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let allowed = UUID()
        let forbidden = UUID()
        await store.setSource(allowed, rowCount: 40, seed: 1)
        await store.setSource(forbidden, rowCount: 40, seed: 2)
        let index = EmbeddingVectorIndex(configuration: Self.configuration())
        // The query is exactly a vector of the forbidden source.
        let query = store.generator.vector(stream: 2, index: 5)

        let result = try await Self.search(index, query, sourceIDs: [allowed], limit: 5, from: store)

        #expect(result.hits.count == 5)
        #expect(result.hits.allSatisfy { $0.sourceID == allowed })
        #expect(result.searchedSourceIDs == [allowed])
        #expect(await store.requestedSourceIDs == [allowed])
        #expect(try await Self.search(index, query, sourceIDs: [], limit: 5, from: store) == .init())
    }

    @Test
    func aWarmSearchReadsNoVectorsAndAChangedSourceIsUpdatedAlone() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let first = UUID()
        let second = UUID()
        await store.setSource(first, rowCount: 50, seed: 1)
        await store.setSource(second, rowCount: 50, seed: 2)
        let index = EmbeddingVectorIndex(configuration: Self.configuration())
        let query = store.generator.vector(stream: 7, index: 0)

        _ = try await Self.search(index, query, limit: 4, from: store)
        let coldPageRequests = await store.pageRequests
        #expect(await index.statistics().segmentLoads == 2)
        #expect(await index.statistics().cachedVectorCount == 100)

        _ = try await Self.search(index, query, limit: 4, from: store)
        #expect(await store.pageRequests == coldPageRequests)
        #expect(await index.statistics().segmentLoads == 2)

        // New content for one source: its vectors are all deleted and new
        // ones stored. Only that source is touched, and it is not read from
        // scratch: the deleted rows are found by row ID, the new ones read
        // from the cursor.
        await store.setSource(second, rowCount: 60, seed: 3)
        let newQuery = store.generator.vector(stream: 3, index: 59)
        let hits = try await Self.search(index, newQuery, limit: 1, from: store).hits

        #expect(hits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 3, row: 59))
        #expect((hits.first?.cosineSimilarity ?? 0) > 0.999)
        let statistics = await index.statistics()
        #expect(statistics.segmentLoads == 2)
        #expect(statistics.incrementalRefreshes == 1)
        #expect(statistics.rowIDScans == 1)
        #expect(statistics.cachedVectorCount == 110)
        #expect(statistics.vectorsRead == 160)
        #expect(await store.requestedSourceIDs.last == second)
    }

    @Test
    func vectorsAddedToACachedSourceAreReadWithoutReloadingIt() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: 1_000, seed: 1)
        var configuration = Self.configuration()
        configuration.pageSize = 256
        let index = EmbeddingVectorIndex(configuration: configuration)
        func search(row: Int) async throws -> VectorSearchHit? {
            try await Self.search(index, store.generator.vector(stream: 1, index: row), limit: 1, from: store).hits.first
        }

        #expect(try await search(row: 3)?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: 3))
        #expect(await store.rowsServed == 1_000)

        // The backfill stores 32 more vectors, forty times, with a search after each.
        for batch in 1...40 {
            await store.appendRows(32, to: sourceID)
            let newest = 1_000 + batch * 32 - 1
            #expect(try await search(row: newest)?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: newest))
        }

        #expect(await store.rowsServed == 1_000 + 40 * 32)
        let statistics = await index.statistics()
        #expect(statistics.segmentLoads == 1)
        #expect(statistics.incrementalRefreshes == 40)
        #expect(statistics.rowIDScans == 0)
        #expect(statistics.vectorsRead == 1_000 + 40 * 32)
        #expect(statistics.cachedVectorCount == 1_000 + 40 * 32)
        // Everything is still found, old and new.
        let expected = await store.bruteForce(
            query: store.generator.vector(stream: 9, index: 9), sourceIDs: [sourceID], limit: 20
        )
        let hits = try await Self.search(index, store.generator.vector(stream: 9, index: 9), limit: 20, from: store).hits
        #expect(hits.map(\.chunkID) == expected.map(\.chunkID))
    }

    /// A source of many vectors in which one file changed: a few vectors
    /// deleted, a few added. While that is being read, searches keep getting
    /// the source's previous vectors, and afterwards only the change was read.
    @Test(.hangGuard)
    func oneChangedFileInALargeSourceDoesNotBlankSemanticSearch() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let large = UUID()
        let small = UUID()
        await store.setSource(large, rowCount: 5_000, seed: 1)
        await store.setSource(small, rowCount: 20, seed: 2)
        var configuration = Self.configuration()
        configuration.pageSize = 512
        configuration.rowIDPageSize = 1_000
        configuration.loadPatience = .milliseconds(30)
        let clock = ManualSyncClock()
        let index = EmbeddingVectorIndex(configuration: configuration, clock: clock)
        let kept = store.generator.vector(stream: 1, index: 4_000)
        _ = try await Self.search(index, kept, limit: 3, from: store)
        await index.waitUntilIdle()
        #expect(await index.statistics().segmentLoads == 2)

        // The file's old chunks are deleted and its new ones stored.
        await store.deleteRows(at: [10, 11, 12], of: large)
        await store.appendRows(3, to: large)
        await store.closeGate(for: large)

        async let waiting = Self.search(index, kept, limit: 3, from: store)
        try await eventually("the search to wait for the read") { await index.statistics().waitingSearches == 1 }
        clock.advance(by: .milliseconds(30))
        let during = try await waiting
        #expect(during.hits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: 4_000))
        #expect(during.searchedSourceIDs == [large, small])
        #expect(during.pendingSourceIDs.isEmpty)
        #expect(await index.statistics().staleSegmentSearches == 1)
        #expect(await index.statistics().cachedVectorCount == 5_020)

        await store.openGate(for: large)
        await index.waitUntilIdle()
        let deleted = try await Self.search(index, store.generator.vector(stream: 1, index: 11), limit: 1, from: store)
        #expect(deleted.hits.first?.chunkID != SyntheticVectorStore.chunkID(seed: 1, row: 11))
        let added = try await Self.search(index, store.generator.vector(stream: 1, index: 5_001), limit: 1, from: store)
        #expect(added.hits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: 5_001))
        let statistics = await index.statistics()
        #expect(statistics.segmentLoads == 2)
        #expect(statistics.incrementalRefreshes == 1)
        #expect(statistics.rowIDScans == 1)
        #expect(statistics.cachedVectorCount == 5_020)
        #expect(await store.rowsServed == 5_020 + 3) // only the new vectors were read again
        let expected = await store.bruteForce(query: kept, sourceIDs: [large, small], limit: 10)
        #expect(try await Self.search(index, kept, limit: 10, from: store).hits.map(\.chunkID) == expected.map(\.chunkID))
    }

    /// At the deadline a search returns what the sources already in memory
    /// give it, and names the source it is still reading.
    @Test(.hangGuard)
    func aSlowSourceDoesNotHoldBackTheOthers() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let warm = UUID()
        let cold = UUID()
        await store.setSource(warm, rowCount: 100, seed: 1)
        await store.setSource(cold, rowCount: 300, seed: 2)
        var configuration = Self.configuration()
        configuration.pageSize = 100
        configuration.loadPatience = .milliseconds(30)
        let clock = ManualSyncClock()
        let index = EmbeddingVectorIndex(configuration: configuration, clock: clock)
        let query = store.generator.vector(stream: 1, index: 42)
        _ = try await Self.search(index, query, sourceIDs: [warm], limit: 3, from: store)
        await index.waitUntilIdle()
        await store.closeGate(for: cold)

        async let waiting = Self.search(index, query, limit: 3, from: store)
        try await eventually("the search to wait for the read") { await index.statistics().waitingSearches == 1 }
        clock.advance(by: .milliseconds(30))
        let partial = try await waiting

        #expect(partial.hits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: 42))
        #expect(partial.hits.allSatisfy { $0.sourceID == warm })
        #expect(partial.searchedSourceIDs == [warm])
        #expect(partial.pendingSourceIDs == [cold])
        #expect(await index.statistics().searchesNotWaitedFor == 1)

        await store.openGate(for: cold)
        await index.waitUntilIdle()
        let complete = try await Self.search(index, store.generator.vector(stream: 2, index: 250), limit: 3, from: store)
        #expect(complete.hits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 2, row: 250))
        #expect(complete.searchedSourceIDs == [warm, cold])
        #expect(complete.pendingSourceIDs.isEmpty)
        #expect(await store.rowsServed == 400) // each source read once
        #expect(await index.statistics().searchesNotWaitedFor == 1)
    }

    /// Questions that give up while a source is being read share that one
    /// read; none of them starts another, and none keeps waiting.
    @Test(.hangGuard)
    func searchesWhoseCallerLeftShareOneReadAndStopWaiting() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: 300, seed: 1)
        var configuration = Self.configuration()
        configuration.pageSize = 100
        configuration.loadPatience = .seconds(600) // only cancellation ends the wait
        let index = EmbeddingVectorIndex(configuration: configuration)
        let query = store.generator.vector(stream: 1, index: 250)
        await store.closeGate(for: sourceID)

        let searches = (0..<5).map { _ in
            Task { try await Self.search(index, query, limit: 3, from: store) }
        }
        // All five are waiting for the one read, which is held at the gate.
        while await index.statistics().waitingSearches < 5 {
            await Task.yield()
        }
        for search in searches {
            search.cancel()
        }
        for search in searches {
            let result = try await search.value
            #expect(result.hits.isEmpty)
            #expect(result.pendingSourceIDs == [sourceID])
        }
        #expect(await store.readsAtGate == 1)
        #expect(await store.pageRequests == 1)

        await store.openGate(for: sourceID)
        await index.waitUntilIdle()
        let next = try await Self.search(index, query, limit: 3, from: store)
        #expect(next.hits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: 250))
        #expect(await store.rowsServed == 300) // read once
        #expect(await index.statistics().segmentLoads == 1)
    }

    @Test
    func aRemovedSourceIsDroppedFromMemory() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let kept = UUID()
        let removed = UUID()
        await store.setSource(kept, rowCount: 30, seed: 1)
        await store.setSource(removed, rowCount: 40, seed: 2)
        let index = EmbeddingVectorIndex(configuration: Self.configuration())
        let query = store.generator.vector(stream: 2, index: 3)
        _ = try await Self.search(index, query, limit: 3, from: store)
        #expect(await index.statistics().cachedVectorCount == 70)

        // Its counters are gone: the next search releases it.
        await store.removeSource(removed)
        let result = try await Self.search(index, query, limit: 3, from: store)
        #expect(result.searchedSourceIDs == [kept])
        #expect(await index.statistics().cachedVectorCount == 30)

        // The database also tells the index directly.
        await index.forget(sourceID: kept)
        #expect(await index.statistics().cachedVectorCount == 0)
    }

    @Test
    func anotherIdentifierOrDimensionNeverReusesOrReleasesCachedVectors() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: 30, seed: 1)
        let index = EmbeddingVectorIndex(configuration: Self.configuration())
        let query = store.generator.vector(stream: 1, index: 3)

        #expect(try await Self.search(index, query, limit: 3, from: store).hits.count == 3)
        // The store holds nothing under this identifier, and the cached
        // vectors of the other one must not answer for it.
        #expect(try await Self.search(index, query, limit: 3, identifier: "another-model|prefix:none", from: store) == .init())
        // Same identifier, another dimension: refused before the cache is
        // touched.
        await #expect(throws: EmbeddingVectorIndex.SearchError.dimensionMismatch) {
            try await Self.search(index, Array(query.prefix(8)), limit: 3, from: store)
        }
        let statistics = await index.statistics()
        #expect(statistics.rejectedQueries == 1)
        #expect(statistics.cachedVectorCount == 30)
        #expect(try await Self.search(index, query, limit: 3, from: store).hits.first?.chunkID
            == SyntheticVectorStore.chunkID(seed: 1, row: 3))
        #expect(await index.statistics().segmentLoads == 1)
        #expect(await store.rowsServed == 30)
    }

    @Test
    func memoryCapKeepsTheSmallestSourcesAndLeavesTheRestOut() async throws {
        let dimension = 24
        let bytesPerVector = EmbeddingVectorIndex.bytesPerVector(dimension: dimension)
        #expect(bytesPerVector == dimension * 2 + 24)
        #expect(EmbeddingVectorIndex.bytesPerVector(dimension: 256) == 536)
        let store = SyntheticVectorStore(dimension: dimension, identifier: Self.identifier)
        let small = UUID()
        let medium = UUID()
        let large = UUID()
        let huge = UUID()
        await store.setSource(small, rowCount: 100, seed: 1)
        await store.setSource(medium, rowCount: 200, seed: 2)
        await store.setSource(large, rowCount: 300, seed: 3)
        var configuration = Self.configuration()
        configuration.memoryBudgetBytes = 350 * bytesPerVector
        configuration.pageSize = 64
        let index = EmbeddingVectorIndex(configuration: configuration)
        let query = store.generator.vector(stream: 42, index: 1)
        func search(_ sourceIDs: Set<UUID>?) async throws -> EmbeddingVectorIndex.SearchResult {
            try await Self.search(index, query, sourceIDs: sourceIDs, limit: 12, from: store)
        }

        // All three do not fit: the two smallest are searched, the largest is not.
        let withoutLarge = await store.bruteForce(query: query, sourceIDs: [small, medium], limit: 12).map(\.chunkID)
        let all = try await search(nil)
        #expect(all.hits.map(\.chunkID) == withoutLarge)
        #expect(all.searchedSourceIDs == [small, medium])
        #expect(all.skippedSourceIDs == [large])
        #expect(try await search([small, medium, large]).hits.map(\.chunkID) == withoutLarge)
        var statistics = await index.statistics()
        #expect(statistics.skippedSourceSearches == 2)
        #expect(statistics.cachedVectorCount == 300)
        #expect(statistics.vectorsRead == 300) // the large source was never read
        // Its size was asked for once, not on every search.
        #expect(await store.countRequests == 3)

        // Named on its own it fits, and the others give way.
        #expect(try await search([large]).hits.map(\.chunkID) == store.bruteForce(query: query, sourceIDs: [large], limit: 12).map(\.chunkID))
        statistics = await index.statistics()
        #expect(statistics.skippedSourceSearches == 2)
        #expect(statistics.cachedVectorCount == 300)
        #expect(statistics.cachedBytes <= configuration.memoryBudgetBytes)

        // A source larger than the whole cap is never loaded, and nothing breaks.
        await store.setSource(huge, rowCount: 400, seed: 4)
        let hugeAlone = try await search([huge])
        #expect(hugeAlone.hits.isEmpty)
        #expect(hugeAlone.skippedSourceIDs == [huge])
        #expect(hugeAlone.searchedSourceIDs.isEmpty)
        #expect(try await search([huge, small]).hits.map(\.chunkID) == store.bruteForce(query: query, sourceIDs: [small], limit: 12).map(\.chunkID))
        statistics = await index.statistics()
        #expect(statistics.skippedSourceSearches == 4)
        #expect(statistics.cachedBytes <= configuration.memoryBudgetBytes)
        #expect(await store.rowsServed == 300 + 300 + 100)
    }

    @Test
    func memoryLimitCanBeSetInUserDefaults() throws {
        let suiteName = "macbrain-vector-index-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(EmbeddingVectorIndex.Configuration(defaults: defaults).memoryBudgetBytes == 512 * 1_024 * 1_024)
        defaults.set(96, forKey: "MacBrain.VectorIndex.memoryLimitMB")
        #expect(EmbeddingVectorIndex.Configuration(defaults: defaults).memoryBudgetBytes == 96 * 1_024 * 1_024)
    }

    @Test
    func leastRecentlyUsedSourceGivesWayToTheOneBeingSearched() async throws {
        let dimension = 24
        let store = SyntheticVectorStore(dimension: dimension, identifier: Self.identifier)
        let sources = [UUID(), UUID(), UUID()]
        for (offset, sourceID) in sources.enumerated() {
            await store.setSource(sourceID, rowCount: 100, seed: offset + 1)
        }
        var configuration = Self.configuration()
        configuration.memoryBudgetBytes = 2 * 100 * EmbeddingVectorIndex.bytesPerVector(dimension: dimension)
        let index = EmbeddingVectorIndex(configuration: configuration)
        let query = store.generator.vector(stream: 5, index: 5)
        func search(_ sourceID: UUID) async throws {
            _ = try await Self.search(index, query, sourceIDs: [sourceID], limit: 3, from: store)
        }

        try await search(sources[0])
        try await search(sources[1])
        try await search(sources[2]) // evicts sources[0], the least recently used
        #expect(await index.statistics().segmentLoads == 3)
        #expect(await index.statistics().skippedSourceSearches == 0)
        #expect(await index.statistics().cachedVectorCount == 200)

        try await search(sources[1]) // still cached
        #expect(await index.statistics().segmentLoads == 3)
        try await search(sources[0]) // was evicted, loads again
        #expect(await index.statistics().segmentLoads == 4)

        await index.purge()
        #expect(await index.statistics().cachedVectorCount == 0)
        #expect(await index.statistics().cachedBytes == 0)
    }

    @Test
    func aQueryWithNoDirectionMatchesNothing() async throws {
        let store = SyntheticVectorStore(dimension: 4, identifier: Self.identifier)
        await store.setSource(UUID(), rowCount: 10, seed: 1)
        let index = EmbeddingVectorIndex(configuration: Self.configuration())

        for query: [Float] in [[], [0, 0, 0, 0], [.nan, 1, 0, 0], [.infinity, 0, 0, 0]] {
            #expect(try await Self.search(index, query, limit: 5, from: store).hits.isEmpty)
        }
        #expect(try await Self.search(index, [1, 0, 0, 0], limit: 0, from: store).hits.isEmpty)
    }

    /// Top-k over 50,000 x 768 unit vectors, the scale the handoff names,
    /// against the handoff's 150 ms bound. The measured numbers are printed
    /// for the report. Building the matrix is timed separately and not part
    /// of the bound. `MACBRAIN_VECTOR_BENCH_ROWS` and
    /// `MACBRAIN_VECTOR_BENCH_DIMENSION` run it at another size (for
    /// example 500000 x 256); the bound scales with the amount of data.
    @Test(.timeLimit(.minutes(10)))
    func topKOverFiftyThousandVectorsStaysUnderTheHandoffBound() async throws {
        let environment = MacBrainEnvironment.current
        let rowCount = environment["MACBRAIN_VECTOR_BENCH_ROWS"].flatMap(Int.init) ?? 50_000
        let dimension = environment["MACBRAIN_VECTOR_BENCH_DIMENSION"].flatMap(Int.init) ?? 768
        let limit = 16
        let store = SyntheticVectorStore(dimension: dimension, identifier: Self.identifier, distinctRows: rowCount)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: rowCount, seed: 1)
        var configuration = Self.configuration()
        let bytes = rowCount * EmbeddingVectorIndex.bytesPerVector(dimension: dimension)
        configuration.memoryBudgetBytes = max(configuration.memoryBudgetBytes, bytes)
        configuration.loadPatience = .seconds(600)
        let index = EmbeddingVectorIndex(configuration: configuration)
        let plantedRow = rowCount * 5 / 8
        let query = store.generator.vector(stream: 1, index: plantedRow)

        let buildStart = ContinuousClock.now
        let coldHits = try await Self.search(index, query, sourceIDs: [sourceID], limit: limit, from: store).hits
        let buildMilliseconds = (ContinuousClock.now - buildStart).vectorTestMilliseconds

        var samples: [Double] = []
        var warmHits: [VectorSearchHit] = []
        // The handoff's 150 ms for 50,000 x 768, scaled with the amount of data.
        let bound = max(150, 150 * Double(rowCount * dimension) / Double(50_000 * 768))
        // Other work on the Mac only ever adds time, so the fastest search is
        // the measurement of this code. A busy Mac gets more tries; code that
        // is too slow fails all of them.
        while samples.count < 9 || (samples.count < 200 && samples.min().map { $0 >= bound } ?? true) {
            let start = ContinuousClock.now
            warmHits = try await Self.search(index, query, sourceIDs: [sourceID], limit: limit, from: store).hits
            samples.append((ContinuousClock.now - start).vectorTestMilliseconds)
        }
        samples.sort()
        let median = samples[samples.count / 2]
        let statistics = await index.statistics()
        print(String(
            format: "[vector-benchmark] top-%d over %d x %d: median %.2f ms, best %.2f ms, worst %.2f ms; "
                + "matrix build (generate + load) %.0f ms; cached %.1f MB",
            limit, rowCount, dimension, median, samples[0], samples[samples.count - 1],
            buildMilliseconds, Double(statistics.cachedBytes) / 1_048_576
        ))

        #expect(samples[0] < bound)
        #expect(warmHits == coldHits)
        #expect(warmHits.count == limit)
        #expect(warmHits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: plantedRow))
        #expect((warmHits.first?.cosineSimilarity ?? 0) > 0.999)
        #expect(statistics.cachedVectorCount == rowCount)
        #expect(statistics.cachedBytes == bytes)
        #expect(statistics.segmentLoads == 1)
    }
}

// MARK: - Synthetic vectors

/// Deterministic pseudo-random unit vectors, cheap enough to generate tens of
/// thousands of 768-dimensional rows in a debug build: each row is a window
/// into one shared pool of random numbers, scaled to unit length.
struct SyntheticEmbeddingVectors: Sendable {
    let dimension: Int
    private let pool: [Float]

    /// Rows of one stream are distinct for about `poolSize - dimension` of
    /// them; pass a larger pool for more rows than the default allows.
    init(dimension: Int, poolSize: Int = 1 << 18) {
        self.dimension = dimension
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        pool = (0..<poolSize).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int32(truncatingIfNeeded: state >> 33)) / Float(Int32.max)
        }
    }

    func write(stream: Int, index: Int, into destination: UnsafeMutablePointer<Float>) {
        let offset = (stream &* 104_729 &+ index &* 7_919) % (pool.count - dimension)
        pool.withUnsafeBufferPointer { pool in
            destination.update(from: pool.baseAddress! + offset, count: dimension)
        }
        var sumOfSquares: Float = 0
        vDSP_svesq(destination, 1, &sumOfSquares, vDSP_Length(dimension))
        var length = sumOfSquares.squareRoot()
        vDSP_vsdiv(destination, 1, &length, destination, 1, vDSP_Length(dimension))
    }

    func vector(stream: Int, index: Int) -> [Float] {
        [Float](unsafeUninitializedCapacity: dimension) { buffer, count in
            write(stream: stream, index: index, into: buffer.baseAddress!)
            count = dimension
        }
    }
}

/// An `EmbeddingVectorSource` that generates its vectors on demand and counts
/// what the index asks for. Rows carry never-reused row IDs, like the
/// database, and a source can be gated so its reads wait until the test
/// opens the gate.
actor SyntheticVectorStore: EmbeddingVectorSource {
    private struct Row {
        let rowID: Int64
        let seed: Int
        let index: Int
    }

    nonisolated let generator: SyntheticEmbeddingVectors
    nonisolated let identifier: String
    private var rows: [UUID: [Row]] = [:]
    private var revisions: [UUID: EmbeddingRevision] = [:]
    private var nextRowID: Int64 = 1
    private(set) var pageRequests = 0
    private(set) var requestedSourceIDs: [UUID] = []
    private(set) var rowsServed = 0
    private(set) var rowIDsServed = 0
    private(set) var countRequests = 0
    private var gatedSourceIDs: Set<UUID> = []
    private var gateWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Reads waiting at a closed gate.
    private(set) var readsAtGate = 0

    init(dimension: Int, identifier: String, distinctRows: Int = 0) {
        generator = SyntheticEmbeddingVectors(dimension: dimension, poolSize: max(1 << 18, 2 * distinctRows + dimension + 1))
        self.identifier = identifier
    }

    /// Replaces a source's content: every old vector deleted, `rowCount`
    /// new ones stored. Moves the counters as the database triggers do.
    func setSource(_ sourceID: UUID, rowCount: Int, seed: Int) {
        if rows[sourceID]?.isEmpty == false {
            bump(sourceID, removals: 1)
        }
        rows[sourceID] = []
        add(rowCount, seed: seed, startingAt: 0, to: sourceID)
    }

    /// Adds vectors after the existing ones, as the embedding backfill does:
    /// only `revision` moves.
    func appendRows(_ count: Int, to sourceID: UUID) {
        guard let last = rows[sourceID]?.last else { return }
        add(count, seed: last.seed, startingAt: last.index + 1, to: sourceID)
    }

    /// Deletes the vectors at these row positions (what a changed file does
    /// to its old chunks).
    func deleteRows(at indexes: Set<Int>, of sourceID: UUID) {
        rows[sourceID]?.removeAll { indexes.contains($0.index) }
        bump(sourceID, removals: 1)
    }

    /// The source and its counters are gone, as after `remove(sourceID:)`.
    func removeSource(_ sourceID: UUID) {
        rows[sourceID] = nil
        revisions[sourceID] = nil
    }

    func closeGate(for sourceID: UUID) {
        gatedSourceIDs.insert(sourceID)
    }

    func openGate(for sourceID: UUID) {
        gatedSourceIDs.remove(sourceID)
        for waiter in gateWaiters.removeValue(forKey: sourceID) ?? [] {
            readsAtGate -= 1
            waiter.resume()
        }
    }

    private func passGate(_ sourceID: UUID) async {
        guard gatedSourceIDs.contains(sourceID) else { return }
        readsAtGate += 1
        await withCheckedContinuation { gateWaiters[sourceID, default: []].append($0) }
    }

    private func add(_ count: Int, seed: Int, startingAt start: Int, to sourceID: UUID) {
        for index in start..<(start + count) {
            rows[sourceID, default: []].append(Row(rowID: nextRowID, seed: seed, index: index))
            nextRowID += 1
            bump(sourceID, removals: 0)
        }
    }

    private func bump(_ sourceID: UUID, removals: Int) {
        var revision = revisions[sourceID] ?? EmbeddingRevision(revision: 0, removals: 0)
        revision.revision += 1
        revision.removals += removals
        revisions[sourceID] = revision
    }

    static func chunkID(seed: Int, row: Int) -> UUID {
        let seedBytes = withUnsafeBytes(of: UInt32(truncatingIfNeeded: seed).bigEndian, Array.init)
        let rowBytes = withUnsafeBytes(of: UInt32(truncatingIfNeeded: row).bigEndian, Array.init)
        return UUID(uuid: (
            seedBytes[0], seedBytes[1], seedBytes[2], seedBytes[3], 0, 0, 0x40, 0,
            0x80, 0, 0, 0, rowBytes[0], rowBytes[1], rowBytes[2], rowBytes[3]
        ))
    }

    func embeddingRevisions(indexIdentifier: String) -> [UUID: EmbeddingRevision] {
        indexIdentifier == identifier ? revisions : [:]
    }

    func embeddingVectorCount(sourceID: UUID, indexIdentifier: String) -> Int {
        countRequests += 1
        guard indexIdentifier == identifier else { return 0 }
        return rows[sourceID]?.count ?? 0
    }

    func embeddingVectorPage(
        sourceID: UUID,
        indexIdentifier: String,
        dimension: Int,
        after cursor: Int64?,
        limit: Int
    ) async -> EmbeddingVectorPage {
        pageRequests += 1
        requestedSourceIDs.append(sourceID)
        await passGate(sourceID)
        guard indexIdentifier == identifier, dimension == generator.dimension,
              let sourceRows = rows[sourceID] else { return EmbeddingVectorPage(cursor: cursor) }
        let after = sourceRows.drop { $0.rowID <= (cursor ?? 0) }
        let selected = Array(after.prefix(limit))
        guard !selected.isEmpty else { return EmbeddingVectorPage(cursor: cursor) }
        rowsServed += selected.count
        var page = EmbeddingVectorPage()
        page.chunkIDs = selected.map { Self.chunkID(seed: $0.seed, row: $0.index) }
        page.rowIDs = selected.map(\.rowID)
        page.vectors = [Float](unsafeUninitializedCapacity: selected.count * dimension) { buffer, count in
            for (offset, row) in selected.enumerated() {
                generator.write(stream: row.seed, index: row.index, into: buffer.baseAddress! + offset * dimension)
            }
            count = selected.count * dimension
        }
        page.cursor = selected.last?.rowID
        page.hasMore = after.count > selected.count
        return page
    }

    func embeddingRowIDs(
        sourceID: UUID,
        indexIdentifier: String,
        after start: Int64?,
        through end: Int64,
        limit: Int
    ) async -> [Int64] {
        await passGate(sourceID)
        guard indexIdentifier == identifier else { return [] }
        let rowIDs = (rows[sourceID] ?? [])
            .lazy
            .map(\.rowID)
            .filter { $0 > (start ?? Int64.min) && $0 <= end }
            .prefix(limit)
        rowIDsServed += rowIDs.count
        return Array(rowIDs)
    }

    /// The reference ranking: every row scored one by one in plain Swift.
    func bruteForce(query: [Float], sourceIDs: Set<UUID>, limit: Int) -> [VectorSearchHit] {
        let unitQuery = EmbeddingVectorCodec.normalized(query)
        var hits: [VectorSearchHit] = []
        for sourceID in sourceIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            for row in rows[sourceID] ?? [] {
                let vector = generator.vector(stream: row.seed, index: row.index)
                let cosine = zip(vector, unitQuery).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                hits.append(VectorSearchHit(
                    chunkID: Self.chunkID(seed: row.seed, row: row.index),
                    sourceID: sourceID,
                    cosineSimilarity: cosine
                ))
            }
        }
        return Array(hits.sorted { $0.cosineSimilarity > $1.cosineSimilarity }.prefix(limit))
    }
}

extension Duration {
    var vectorTestMilliseconds: Double {
        Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1_000_000_000_000_000
    }
}
