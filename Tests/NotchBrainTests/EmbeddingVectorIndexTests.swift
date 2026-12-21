import Accelerate
import Foundation
import Testing
@testable import NotchBrain

/// The in-memory vector index against a synthetic store: ranking, the memory
/// bound, invalidation by revision, and the top-k micro-benchmark.
struct EmbeddingVectorIndexTests {
    private static let identifier = "synthetic|prefix:none|header:test|format:test"

    @Test
    func rankingMatchesBruteForceCosineAcrossPagesAndSources() async throws {
        let store = SyntheticVectorStore(dimension: 24, identifier: Self.identifier)
        let sources = [UUID(), UUID(), UUID()]
        for (offset, sourceID) in sources.enumerated() {
            await store.setSource(sourceID, rowCount: 300, seed: offset + 1)
        }
        var configuration = EmbeddingVectorIndex.Configuration()
        configuration.pageSize = 128
        let index = EmbeddingVectorIndex(configuration: configuration)
        // Not unit length on purpose: the index normalises the query.
        let query = store.generator.vector(stream: 99, index: 7).map { $0 * 3.5 }

        let hits = try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 10, from: store
        )
        let expected = await store.bruteForce(query: query, sourceIDs: Set(sources), limit: 10)

        #expect(hits.map(\.chunkID) == expected.map(\.chunkID))
        #expect(hits.map(\.sourceID) == expected.map(\.sourceID))
        for (hit, reference) in zip(hits, expected) {
            // Components are held as 16-bit floats in memory.
            #expect(abs(hit.cosineSimilarity - reference.cosineSimilarity) < 1e-3)
        }
        #expect(hits.map(\.cosineSimilarity) == hits.map(\.cosineSimilarity).sorted(by: >))
        #expect(hits.allSatisfy { (-1.001...1.001).contains($0.cosineSimilarity) })
    }

    @Test
    func onlyTheRequestedSourcesAreLoadedAndScored() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let allowed = UUID()
        let forbidden = UUID()
        await store.setSource(allowed, rowCount: 40, seed: 1)
        await store.setSource(forbidden, rowCount: 40, seed: 2)
        let index = EmbeddingVectorIndex()
        // The query is exactly a vector of the forbidden source.
        let query = store.generator.vector(stream: 2, index: 5)

        let hits = try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: [allowed], limit: 5, from: store
        )

        #expect(hits.count == 5)
        #expect(hits.allSatisfy { $0.sourceID == allowed })
        #expect(await store.requestedSourceIDs == [allowed])
        #expect(try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: [], limit: 5, from: store
        ).isEmpty)
    }

    @Test
    func aWarmSearchReadsNoVectorsAndAChangedSourceReloadsAlone() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let first = UUID()
        let second = UUID()
        await store.setSource(first, rowCount: 50, seed: 1)
        await store.setSource(second, rowCount: 50, seed: 2)
        let index = EmbeddingVectorIndex()
        let query = store.generator.vector(stream: 7, index: 0)

        _ = try await index.nearest(to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 4, from: store)
        let coldPageRequests = await store.pageRequests
        #expect(await index.statistics().segmentLoads == 2)
        #expect(await index.statistics().cachedVectorCount == 100)

        _ = try await index.nearest(to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 4, from: store)
        #expect(await store.pageRequests == coldPageRequests)
        #expect(await index.statistics().segmentLoads == 2)

        // New content for one source: its revision moves, the other's does not.
        await store.setSource(second, rowCount: 60, seed: 3)
        let newQuery = store.generator.vector(stream: 3, index: 59)
        let hits = try await index.nearest(
            to: newQuery, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 1, from: store
        )

        #expect(hits.first?.chunkID == SyntheticVectorStore.chunkID(seed: 3, row: 59))
        #expect((hits.first?.cosineSimilarity ?? 0) > 0.999)
        #expect(await index.statistics().segmentLoads == 3)
        #expect(await index.statistics().cachedVectorCount == 110)
        #expect(await store.requestedSourceIDs.last == second)
    }

    @Test
    func vectorsAddedToACachedSourceAreReadWithoutReloadingIt() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: 1_000, seed: 1)
        var configuration = EmbeddingVectorIndex.Configuration()
        configuration.pageSize = 256
        let index = EmbeddingVectorIndex(configuration: configuration)
        func search(row: Int) async throws -> VectorSearchHit? {
            try await index.nearest(
                to: store.generator.vector(stream: 1, index: row),
                indexIdentifier: Self.identifier, sourceIDs: nil, limit: 1, from: store
            ).first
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
        #expect(statistics.vectorsRead == 1_000 + 40 * 32)
        #expect(statistics.cachedVectorCount == 1_000 + 40 * 32)
        // Everything is still found, old and new.
        let expected = await store.bruteForce(
            query: store.generator.vector(stream: 9, index: 9), sourceIDs: [sourceID], limit: 20
        )
        let hits = try await index.nearest(
            to: store.generator.vector(stream: 9, index: 9),
            indexIdentifier: Self.identifier, sourceIDs: nil, limit: 20, from: store
        )
        #expect(hits.map(\.chunkID) == expected.map(\.chunkID))
    }

    @Test
    func anotherIdentifierOrDimensionNeverReusesCachedVectors() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: 30, seed: 1)
        let index = EmbeddingVectorIndex()
        let query = store.generator.vector(stream: 1, index: 3)

        #expect(try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 3, from: store
        ).count == 3)
        // The store holds nothing under this identifier, and the cached
        // vectors of the other one must not answer for it.
        #expect(try await index.nearest(
            to: query, indexIdentifier: "another-model|prefix:none", sourceIDs: nil, limit: 3, from: store
        ).isEmpty)
        #expect(await index.statistics().cachedVectorCount == 0)
        // Same identifier, different dimension: nothing comparable.
        #expect(try await index.nearest(
            to: Array(query.prefix(8)), indexIdentifier: Self.identifier, sourceIDs: nil, limit: 3, from: store
        ).isEmpty)
        #expect(try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 3, from: store
        ).first?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: 3))
    }

    @Test
    func memoryCapKeepsTheSmallestSourcesAndLeavesTheRestOut() async throws {
        let dimension = 24
        let bytesPerVector = EmbeddingVectorIndex.bytesPerVector(dimension: dimension)
        #expect(bytesPerVector == dimension * 2 + 16)
        #expect(EmbeddingVectorIndex.bytesPerVector(dimension: 256) == 528)
        let store = SyntheticVectorStore(dimension: dimension, identifier: Self.identifier)
        let small = UUID()
        let medium = UUID()
        let large = UUID()
        let huge = UUID()
        await store.setSource(small, rowCount: 100, seed: 1)
        await store.setSource(medium, rowCount: 200, seed: 2)
        await store.setSource(large, rowCount: 300, seed: 3)
        var configuration = EmbeddingVectorIndex.Configuration()
        configuration.memoryBudgetBytes = 350 * bytesPerVector
        configuration.pageSize = 64
        let index = EmbeddingVectorIndex(configuration: configuration)
        let query = store.generator.vector(stream: 42, index: 1)
        func search(_ sourceIDs: Set<UUID>?) async throws -> [UUID] {
            try await index.nearest(
                to: query, indexIdentifier: Self.identifier, sourceIDs: sourceIDs, limit: 12, from: store
            ).map(\.chunkID)
        }

        // All three do not fit: the two smallest are searched, the largest is not.
        let withoutLarge = await store.bruteForce(query: query, sourceIDs: [small, medium], limit: 12).map(\.chunkID)
        #expect(try await search(nil) == withoutLarge)
        #expect(try await search([small, medium, large]) == withoutLarge)
        var statistics = await index.statistics()
        #expect(statistics.skippedSourceSearches == 2)
        #expect(statistics.cachedVectorCount == 300)
        #expect(statistics.vectorsRead == 300) // the large source was never read
        // Its size was asked for once, not on every search.
        #expect(await store.countRequests == 3)

        // Named on its own it fits, and the others give way.
        #expect(try await search([large]) == store.bruteForce(query: query, sourceIDs: [large], limit: 12).map(\.chunkID))
        statistics = await index.statistics()
        #expect(statistics.skippedSourceSearches == 2)
        #expect(statistics.cachedVectorCount == 300)
        #expect(statistics.cachedBytes <= configuration.memoryBudgetBytes)

        // A source larger than the whole cap is never loaded, and nothing breaks.
        await store.setSource(huge, rowCount: 400, seed: 4)
        #expect(try await search([huge]).isEmpty)
        #expect(try await search([huge, small]) == store.bruteForce(query: query, sourceIDs: [small], limit: 12).map(\.chunkID))
        statistics = await index.statistics()
        #expect(statistics.skippedSourceSearches == 4)
        #expect(statistics.cachedBytes <= configuration.memoryBudgetBytes)
        #expect(await store.rowsServed == 300 + 300 + 100)
    }

    /// A load that takes longer than a question can wait does not hold the
    /// question up, is not thrown away, and is not started twice.
    @Test(.timeLimit(.minutes(1)))
    func aSlowLoadIsNotWaitedForButFinishesForTheNextSearch() async throws {
        let store = SyntheticVectorStore(dimension: 16, identifier: Self.identifier)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: 300, seed: 1)
        await store.setPageDelay(.milliseconds(150)) // three pages: about half a second
        var configuration = EmbeddingVectorIndex.Configuration()
        configuration.pageSize = 100
        configuration.loadPatience = .milliseconds(40)
        let index = EmbeddingVectorIndex(configuration: configuration)
        let query = store.generator.vector(stream: 1, index: 250)

        let start = ContinuousClock.now
        let first = try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 3, from: store
        )
        let waited = (ContinuousClock.now - start).vectorTestMilliseconds

        #expect(first.isEmpty)
        #expect(waited < 400) // returned before the load could have finished
        #expect(await index.statistics().searchesNotWaitedFor == 1)

        await index.waitUntilIdle()
        #expect(await index.statistics().cachedVectorCount == 300)
        await store.setPageDelay(.zero)
        let second = try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 3, from: store
        )
        #expect(second.first?.chunkID == SyntheticVectorStore.chunkID(seed: 1, row: 250))
        #expect(await store.rowsServed == 300) // read once
        #expect(await index.statistics().searchesNotWaitedFor == 1)
    }

    @Test
    func memoryLimitCanBeSetInUserDefaults() throws {
        let suiteName = "notchbrain-vector-index-\(UUID().uuidString)"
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
        var configuration = EmbeddingVectorIndex.Configuration()
        configuration.memoryBudgetBytes = 2 * 100 * EmbeddingVectorIndex.bytesPerVector(dimension: dimension)
        let index = EmbeddingVectorIndex(configuration: configuration)
        let query = store.generator.vector(stream: 5, index: 5)
        func search(_ sourceID: UUID) async throws {
            _ = try await index.nearest(
                to: query, indexIdentifier: Self.identifier, sourceIDs: [sourceID], limit: 3, from: store
            )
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
        let index = EmbeddingVectorIndex()

        for query: [Float] in [[], [0, 0, 0, 0], [.nan, 1, 0, 0], [.infinity, 0, 0, 0]] {
            #expect(try await index.nearest(
                to: query, indexIdentifier: Self.identifier, sourceIDs: nil, limit: 5, from: store
            ).isEmpty)
        }
        #expect(try await index.nearest(
            to: [1, 0, 0, 0], indexIdentifier: Self.identifier, sourceIDs: nil, limit: 0, from: store
        ).isEmpty)
    }

    /// Top-k over 50,000 x 768 unit vectors, the scale the handoff names.
    /// The bound is deliberately loose (a debug build on a busy machine); the
    /// measured numbers are printed for the report. Building the matrix is
    /// timed separately and not part of the bound.
    /// `NOTCHBRAIN_VECTOR_BENCH_ROWS` and `NOTCHBRAIN_VECTOR_BENCH_DIMENSION`
    /// run it at another size (for example 500000 x 256).
    @Test(.timeLimit(.minutes(10)))
    func topKOverFiftyThousandVectorsStaysFarInsideTheRetrievalTimeout() async throws {
        let environment = ProcessInfo.processInfo.environment
        let rowCount = environment["NOTCHBRAIN_VECTOR_BENCH_ROWS"].flatMap(Int.init) ?? 50_000
        let dimension = environment["NOTCHBRAIN_VECTOR_BENCH_DIMENSION"].flatMap(Int.init) ?? 768
        let limit = 16
        let store = SyntheticVectorStore(dimension: dimension, identifier: Self.identifier, distinctRows: rowCount)
        let sourceID = UUID()
        await store.setSource(sourceID, rowCount: rowCount, seed: 1)
        var configuration = EmbeddingVectorIndex.Configuration()
        let bytes = rowCount * EmbeddingVectorIndex.bytesPerVector(dimension: dimension)
        configuration.memoryBudgetBytes = max(configuration.memoryBudgetBytes, bytes)
        let index = EmbeddingVectorIndex(configuration: configuration)
        let plantedRow = rowCount * 5 / 8
        let query = store.generator.vector(stream: 1, index: plantedRow)

        let buildStart = ContinuousClock.now
        let coldHits = try await index.nearest(
            to: query, indexIdentifier: Self.identifier, sourceIDs: [sourceID], limit: limit, from: store
        )
        let buildMilliseconds = (ContinuousClock.now - buildStart).vectorTestMilliseconds

        var samples: [Double] = []
        var warmHits: [VectorSearchHit] = []
        for _ in 0..<9 {
            let start = ContinuousClock.now
            warmHits = try await index.nearest(
                to: query, indexIdentifier: Self.identifier, sourceIDs: [sourceID], limit: limit, from: store
            )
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

        // 1,000 ms for 50,000 x 768, scaled with the amount of data.
        #expect(median < max(1_000, 1_000 * Double(rowCount * dimension) / Double(50_000 * 768)))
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
/// what the index asks for.
actor SyntheticVectorStore: EmbeddingVectorSource {
    private struct Stream {
        var rowCount: Int
        var seed: Int
        var revision: EmbeddingRevision
    }

    nonisolated let generator: SyntheticEmbeddingVectors
    nonisolated let identifier: String
    private var streams: [UUID: Stream] = [:]
    private(set) var pageRequests = 0
    private(set) var requestedSourceIDs: [UUID] = []
    private(set) var rowsServed = 0
    private(set) var countRequests = 0
    private var pageDelay: Duration = .zero

    init(dimension: Int, identifier: String, distinctRows: Int = 0) {
        generator = SyntheticEmbeddingVectors(dimension: dimension, poolSize: max(1 << 18, 2 * distinctRows + dimension + 1))
        self.identifier = identifier
    }

    /// Replaces a source's content. Like the database triggers on a delete or
    /// an update, this moves both counters.
    func setSource(_ sourceID: UUID, rowCount: Int, seed: Int) {
        let previous = streams[sourceID]?.revision ?? EmbeddingRevision(revision: 0, removals: 0)
        streams[sourceID] = Stream(
            rowCount: rowCount,
            seed: seed,
            revision: EmbeddingRevision(revision: previous.revision + 1, removals: previous.removals + 1)
        )
    }

    func setPageDelay(_ delay: Duration) {
        pageDelay = delay
    }

    /// Adds vectors after the existing ones, as the embedding backfill does:
    /// only `revision` moves.
    func appendRows(_ count: Int, to sourceID: UUID) {
        streams[sourceID]?.rowCount += count
        streams[sourceID]?.revision.revision += 1
    }

    static func chunkID(seed: Int, row: Int) -> UUID {
        let seedBytes = withUnsafeBytes(of: UInt32(truncatingIfNeeded: seed).bigEndian, Array.init)
        let rowBytes = withUnsafeBytes(of: UInt32(truncatingIfNeeded: row).bigEndian, Array.init)
        return UUID(uuid: (
            seedBytes[0], seedBytes[1], seedBytes[2], seedBytes[3], 0, 0, 0x40, 0,
            0x80, 0, 0, 0, rowBytes[0], rowBytes[1], rowBytes[2], rowBytes[3]
        ))
    }

    func embeddingRevisions() -> [UUID: EmbeddingRevision] {
        streams.mapValues(\.revision)
    }

    func embeddingVectorCount(sourceID: UUID, indexIdentifier: String) -> Int {
        countRequests += 1
        guard indexIdentifier == identifier else { return 0 }
        return streams[sourceID]?.rowCount ?? 0
    }

    /// The cursor is the number of rows already read.
    func embeddingVectorPage(
        sourceID: UUID,
        indexIdentifier: String,
        dimension: Int,
        after cursor: Int64?,
        limit: Int
    ) async -> EmbeddingVectorPage {
        pageRequests += 1
        requestedSourceIDs.append(sourceID)
        if pageDelay > .zero {
            try? await Task.sleep(for: pageDelay)
        }
        guard indexIdentifier == identifier, dimension == generator.dimension,
              let stream = streams[sourceID] else { return EmbeddingVectorPage(cursor: cursor) }
        let start = cursor.map(Int.init) ?? 0
        let end = min(start + limit, stream.rowCount)
        guard start < end else { return EmbeddingVectorPage(cursor: cursor) }
        rowsServed += end - start
        var page = EmbeddingVectorPage()
        page.chunkIDs = (start..<end).map { Self.chunkID(seed: stream.seed, row: $0) }
        page.vectors = [Float](unsafeUninitializedCapacity: (end - start) * dimension) { buffer, count in
            for row in start..<end {
                generator.write(stream: stream.seed, index: row, into: buffer.baseAddress! + (row - start) * dimension)
            }
            count = (end - start) * dimension
        }
        page.cursor = Int64(end)
        page.hasMore = end < stream.rowCount
        return page
    }

    /// The reference ranking: every row scored one by one in plain Swift.
    func bruteForce(query: [Float], sourceIDs: Set<UUID>, limit: Int) -> [VectorSearchHit] {
        let unitQuery = EmbeddingVectorCodec.normalized(query)
        var hits: [VectorSearchHit] = []
        for sourceID in sourceIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let stream = streams[sourceID] else { continue }
            for row in 0..<stream.rowCount {
                let vector = generator.vector(stream: stream.seed, index: row)
                let cosine = zip(vector, unitQuery).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                hits.append(VectorSearchHit(
                    chunkID: Self.chunkID(seed: stream.seed, row: row),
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
