import Accelerate
import Dispatch
import Foundation
import OSLog

/// Where `EmbeddingVectorIndex` reads stored vectors from. The database is the
/// only production conformer; tests and the benchmark supply synthetic ones.
protocol EmbeddingVectorSource: Sendable {
    /// Change counters per source. Sources that never had a vector are absent.
    func embeddingRevisions() async throws -> [UUID: EmbeddingRevision]

    /// How many vectors one source has under one index identifier, or slightly
    /// more. Used to size the cache before reading.
    func embeddingVectorCount(sourceID: UUID, indexIdentifier: String) async throws -> Int

    /// The next vectors of one source for one index identifier and dimension.
    ///
    /// Pages come in the order the vectors were first stored, so while a
    /// source's `removals` counter stands still, everything written later is
    /// found after the `cursor` of the last page read. `cursor` is `nil` for
    /// the first page.
    func embeddingVectorPage(
        sourceID: UUID,
        indexIdentifier: String,
        dimension: Int,
        after cursor: Int64?,
        limit: Int
    ) async throws -> EmbeddingVectorPage
}

struct EmbeddingRevision: Equatable, Sendable {
    /// Moves on every insert, update and delete of one of the source's vectors.
    var revision: Int
    /// Moves only when a vector was replaced in place or deleted. While it
    /// stands still, vectors were only added.
    var removals: Int
}

/// One page of stored vectors: `chunkIDs.count` rows of unit-length
/// components, row after row in `vectors`.
struct EmbeddingVectorPage: Sendable {
    var chunkIDs: [UUID] = []
    var vectors: [Float] = []
    /// The position of the last vector the store looked at for this page;
    /// `nil` when there was none.
    var cursor: Int64?
    /// Whether the store may hold more vectors after `cursor`.
    var hasMore = false
}

struct VectorSearchHit: Equatable, Sendable {
    let chunkID: UUID
    let sourceID: UUID
    /// Raw cosine similarity to the query, -1...1.
    let cosineSimilarity: Float
}

/// Nearest-neighbour search over stored embeddings, off the database actor
/// and off the main actor.
///
/// Vectors are kept in memory as unit-length blocks per source, for one index
/// identifier at a time. A source is read the first time a search needs it.
/// After that a search costs one small revision query plus one Accelerate
/// matrix-vector product per block: a source whose vectors were only added to
/// (the embedding backfill at work) reads just the new ones, and only a
/// source that had vectors replaced or deleted is read again. Only the
/// sources a search names are scored, and only vectors stored under the
/// identifier it names are ever read.
///
/// Memory has a hard cap, `Configuration.memoryBudgetBytes`. Components are
/// held as 16-bit floats (half the size of the stored Float32; a block is
/// widened into one reused scratch buffer to be scored, which costs about as
/// much as the product itself and moves a cosine by less than 0.001). When
/// the sources a search names do not all fit, the smallest are kept and the
/// rest are left out of that search, which is logged with counts only;
/// keyword search still covers them. The whole cache is also dropped when the
/// system reports memory pressure.
actor EmbeddingVectorIndex {
    struct Configuration: Sendable {
        /// `defaults write com.macbrain.app MacBrain.VectorIndex.memoryLimitMB 1024`
        /// raises (or lowers) the cap without a rebuild.
        static let memoryLimitDefaultsKey = "MacBrain.VectorIndex.memoryLimitMB"

        /// Hard cap on cached vector data. One vector costs
        /// `dimension * 2 + 16` bytes: 528 at 256 dimensions, so the default
        /// 512 MB holds about a million of those (1,552 bytes and about
        /// 345,000 at 768).
        var memoryBudgetBytes = 512 * 1_024 * 1_024
        /// Vectors read from the store per request, and the size of one
        /// in-memory block.
        var pageSize = 2_048
        /// How long a search waits for vectors to be read from the store.
        /// Reading several hundred thousand vectors takes seconds; a search
        /// that would wait longer returns no matches instead (the caller
        /// still has keyword results) while the read finishes in the
        /// background for the next one. Well inside the responder's 3 s
        /// budget for the whole hybrid step, which also embeds the question.
        var loadPatience: Duration = .milliseconds(1_500)

        init() {}

        init(defaults: UserDefaults) {
            let megabytes = defaults.integer(forKey: Self.memoryLimitDefaultsKey)
            if megabytes > 0 {
                memoryBudgetBytes = megabytes * 1_024 * 1_024
            }
        }
    }

    struct Statistics: Equatable, Sendable {
        var cachedVectorCount = 0
        var cachedBytes = 0
        /// Sources read into the cache from scratch.
        var segmentLoads = 0
        /// Times a cached source was brought up to date by reading only the
        /// vectors added since it was loaded.
        var incrementalRefreshes = 0
        /// Times a source was left out of a search because the sources in
        /// scope did not fit under the memory cap together.
        var skippedSourceSearches = 0
        /// Searches that returned without matches because the vectors were
        /// still being read when `loadPatience` ran out.
        var searchesNotWaitedFor = 0
        /// Vectors read from the store, in total.
        var vectorsRead = 0
    }

    private struct CacheKey: Equatable {
        let indexIdentifier: String
        let dimension: Int
    }

    private struct Block {
        var chunkIDs: [UUID]
        /// Row after row of IEEE half-precision components.
        var halves: [UInt16]
    }

    private struct Segment {
        var revision: EmbeddingRevision
        var blocks: [Block] = []
        var rowCount = 0
        /// Where to continue reading when vectors are added.
        var cursor: Int64?
        var lastUsed: UInt64 = 0

        /// Small pages are merged into the last block, so a source that grows
        /// a few vectors at a time does not end up as thousands of blocks.
        mutating func append(_ page: EmbeddingVectorPage, pageSize: Int) {
            rowCount += page.chunkIDs.count
            let halves = EmbeddingVectorIndex.halfPrecision(page.vectors)
            if let last = blocks.indices.last, blocks[last].chunkIDs.count + page.chunkIDs.count <= pageSize {
                blocks[last].chunkIDs.append(contentsOf: page.chunkIDs)
                blocks[last].halves.append(contentsOf: halves)
            } else {
                blocks.append(Block(chunkIDs: page.chunkIDs, halves: halves))
            }
        }
    }

    /// What one requested source needs for the current search.
    private struct Plan {
        let sourceID: UUID
        let revision: EmbeddingRevision
        let rowCount: Int
    }

    private let logger = Logger(subsystem: "com.macbrain.app", category: "vector-index")
    private let configuration: Configuration
    private var cacheKey: CacheKey?
    private var segments: [UUID: Segment] = [:]
    /// Sizes of sources that are not cached, so a source too large to keep is
    /// not counted again on every search.
    private var knownCounts: [UUID: (revision: EmbeddingRevision, rowCount: Int)] = [:]
    private var useCounter: UInt64 = 0
    private var counters = Statistics()
    private var lastSearch: Task<Void, Never>?
    private var memoryPressureObserver: MemoryPressureObserver?

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    static func bytesPerVector(dimension: Int) -> Int {
        dimension * MemoryLayout<UInt16>.size + MemoryLayout<UUID>.size
    }

    /// The `limit` stored vectors closest to `query` among `sourceIDs` (every
    /// source when `nil`), best first, for vectors stored under
    /// `indexIdentifier` with the query's dimension.
    ///
    /// Searches run one at a time, and each runs to the end even if its caller
    /// is cancelled or stops waiting (`Configuration.loadPatience`): a
    /// question that gives up while a large source is still loading leaves
    /// that source loaded for the next one.
    func nearest(
        to query: [Float],
        indexIdentifier: String,
        sourceIDs: Set<UUID>?,
        limit: Int,
        from source: any EmbeddingVectorSource
    ) async throws -> [VectorSearchHit] {
        guard limit > 0, !query.isEmpty, sourceIDs?.isEmpty != true else { return [] }
        let unitQuery = EmbeddingVectorCodec.normalized(query)
        guard unitQuery.contains(where: { $0 != 0 }) else { return [] }

        let previous = lastSearch
        let search = Task {
            await previous?.value
            return try await self.search(
                unitQuery: unitQuery,
                key: CacheKey(indexIdentifier: indexIdentifier, dimension: unitQuery.count),
                sourceIDs: sourceIDs,
                limit: limit,
                source: source
            )
        }
        lastSearch = Task { _ = try? await search.value }

        // Wait for the search, but only so long.
        let (outcomes, outcome) = AsyncStream<Result<[VectorSearchHit], Error>?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        Task {
            outcome.yield(await search.result)
            outcome.finish()
        }
        let patience = configuration.loadPatience
        let deadline = Task {
            try? await Task.sleep(for: patience)
            outcome.yield(nil)
            outcome.finish()
        }
        defer { deadline.cancel() }
        var iterator = outcomes.makeAsyncIterator()
        guard let first = await iterator.next(), let result = first else {
            if !Task.isCancelled {
                counters.searchesNotWaitedFor += 1
                logger.notice("Vector search returned without matches: the index was still loading after its wait")
            }
            return []
        }
        return try result.get()
    }

    /// Drops every cached vector. The next search reloads what it needs.
    func purge() {
        segments.removeAll()
    }

    /// Returns once no search (and so no load) is running.
    func waitUntilIdle() async {
        await lastSearch?.value
    }

    func statistics() -> Statistics {
        var statistics = counters
        statistics.cachedVectorCount = segments.values.reduce(0) { $0 + $1.rowCount }
        statistics.cachedBytes = cachedBytes(dimension: cacheKey?.dimension ?? 0)
        return statistics
    }

    private func search(
        unitQuery: [Float],
        key: CacheKey,
        sourceIDs: Set<UUID>?,
        limit: Int,
        source: any EmbeddingVectorSource
    ) async throws -> [VectorSearchHit] {
        if cacheKey != key {
            segments.removeAll()
            knownCounts.removeAll()
            cacheKey = key
        }
        let bytesPerVector = Self.bytesPerVector(dimension: key.dimension)
        let budget = configuration.memoryBudgetBytes
        let revisions = try await source.embeddingRevisions()
        // A source that had vectors replaced or deleted is read again when it
        // is next searched; its memory is released now.
        segments = segments.filter { revisions[$0.key]?.removals == $0.value.revision.removals }
        knownCounts = knownCounts.filter { revisions[$0.key] == $0.value.revision }

        // What each source in scope holds.
        var plans: [Plan] = []
        for sourceID in (sourceIDs ?? Set(revisions.keys)).sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let revision = revisions[sourceID] else { continue }
            if let cached = segments[sourceID], cached.revision == revision {
                plans.append(Plan(sourceID: sourceID, revision: revision, rowCount: cached.rowCount))
            } else if let known = knownCounts[sourceID] {
                plans.append(Plan(sourceID: sourceID, revision: revision, rowCount: known.rowCount))
            } else {
                let count = try await source.embeddingVectorCount(sourceID: sourceID, indexIdentifier: key.indexIdentifier)
                knownCounts[sourceID] = (revision, count)
                plans.append(Plan(
                    sourceID: sourceID,
                    revision: revision,
                    rowCount: max(count, segments[sourceID]?.rowCount ?? 0)
                ))
            }
        }

        // The hard cap. Smallest sources first, so that one huge source
        // cannot push every other one out of a search.
        var admitted: [UUID: Plan] = [:]
        var admittedBytes = 0
        var skippedVectorCount = 0
        for plan in plans.sorted(by: { ($0.rowCount, $0.sourceID.uuidString) < ($1.rowCount, $1.sourceID.uuidString) }) {
            let bytes = plan.rowCount * bytesPerVector
            if admittedBytes + bytes <= budget {
                admitted[plan.sourceID] = plan
                admittedBytes += bytes
            } else {
                skippedVectorCount += plan.rowCount
                segments[plan.sourceID] = nil
            }
        }
        let skippedSourceCount = plans.count - admitted.count
        if skippedSourceCount > 0 {
            counters.skippedSourceSearches += skippedSourceCount
            // Counts only: no source names, no text.
            logger.notice(
                "Vector search left out sources over the memory cap: skipped_sources \(skippedSourceCount, privacy: .public), skipped_vectors \(skippedVectorCount, privacy: .public), searched_sources \(admitted.count, privacy: .public), cap_mb \(budget / 1_048_576, privacy: .public)"
            )
        }
        // Make room among what is cached for sources outside this search,
        // least recently used first.
        var otherBytes = segments.filter { admitted[$0.key] == nil }.values.reduce(0) { $0 + $1.rowCount } * bytesPerVector
        for (sourceID, segment) in segments.filter({ admitted[$0.key] == nil }).sorted(by: { $0.value.lastUsed < $1.value.lastUsed })
        where admittedBytes + otherBytes > budget {
            otherBytes -= segment.rowCount * bytesPerVector
            segments[sourceID] = nil
        }

        var best = TopMatches(limit: limit)
        var scratch: [Float] = []
        for plan in plans {
            guard admitted[plan.sourceID] != nil else { continue }
            let sourceID = plan.sourceID
            useCounter += 1

            if let cached = segments[sourceID], cached.revision == plan.revision {
                segments[sourceID]?.lastUsed = useCounter
                Self.score(cached, sourceID: sourceID, query: unitQuery, scratch: &scratch, into: &best)
                continue
            }

            // What is cached here, if anything, only lacks vectors added since.
            // The revision was read before the vectors: a vector written while
            // this runs leaves the segment one revision behind, and the next
            // search continues from `cursor`.
            var segment = segments.removeValue(forKey: sourceID) ?? Segment(revision: plan.revision)
            let isRefresh = segment.cursor != nil
            let pageSize = configuration.pageSize
            let cursor = try await forEachPage(of: sourceID, key: key, after: segment.cursor, from: source) { page in
                segment.append(page, pageSize: pageSize)
            }
            segment.cursor = cursor
            segment.revision = plan.revision
            segment.lastUsed = useCounter
            Self.score(segment, sourceID: sourceID, query: unitQuery, scratch: &scratch, into: &best)
            knownCounts[sourceID] = nil
            if cacheKey == key, cachedBytes(dimension: key.dimension) + segment.rowCount * bytesPerVector <= budget {
                segments[sourceID] = segment
                if isRefresh {
                    counters.incrementalRefreshes += 1
                } else {
                    counters.segmentLoads += 1
                }
                observeMemoryPressure()
            }
        }
        return best.sorted()
    }

    private func cachedBytes(dimension: Int) -> Int {
        segments.values.reduce(0) { $0 + $1.rowCount } * Self.bytesPerVector(dimension: dimension)
    }

    /// Reads a source's vectors after `start` page by page. Returns the
    /// cursor of the last vector read.
    private func forEachPage(
        of sourceID: UUID,
        key: CacheKey,
        after start: Int64?,
        from source: any EmbeddingVectorSource,
        _ body: (EmbeddingVectorPage) -> Void
    ) async throws -> Int64? {
        var cursor = start
        while true {
            let page = try await source.embeddingVectorPage(
                sourceID: sourceID,
                indexIdentifier: key.indexIdentifier,
                dimension: key.dimension,
                after: cursor,
                limit: configuration.pageSize
            )
            if !page.chunkIDs.isEmpty, page.vectors.count == page.chunkIDs.count * key.dimension {
                counters.vectorsRead += page.chunkIDs.count
                body(page)
            }
            guard page.hasMore, let next = page.cursor, next != cursor else {
                return page.cursor ?? cursor
            }
            cursor = next
        }
    }

    private func observeMemoryPressure() {
        guard memoryPressureObserver == nil else { return }
        memoryPressureObserver = MemoryPressureObserver { [weak self] in
            Task { await self?.purge() }
        }
    }

    /// Scores every vector of a segment: each block is widened to Float32 in
    /// `scratch` and multiplied with the query in one call.
    private static func score(
        _ segment: Segment,
        sourceID: UUID,
        query: [Float],
        scratch: inout [Float],
        into best: inout TopMatches
    ) {
        for block in segment.blocks where !block.chunkIDs.isEmpty {
            if scratch.count < block.halves.count {
                scratch = [Float](repeating: 0, count: block.halves.count)
            }
            block.halves.withUnsafeBytes { halves in
                scratch.withUnsafeMutableBytes { floats in
                    var source = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: halves.baseAddress),
                        height: 1,
                        width: vImagePixelCount(block.halves.count),
                        rowBytes: block.halves.count * MemoryLayout<UInt16>.size
                    )
                    var destination = vImage_Buffer(
                        data: floats.baseAddress,
                        height: 1,
                        width: vImagePixelCount(block.halves.count),
                        rowBytes: block.halves.count * MemoryLayout<Float>.size
                    )
                    vImageConvert_Planar16FtoPlanarF(&source, &destination, vImage_Flags(kvImageNoFlags))
                }
            }
            scratch.withUnsafeBufferPointer { floats in
                best.score(vectors: floats.baseAddress!, chunkIDs: block.chunkIDs, sourceID: sourceID, query: query)
            }
        }
    }

    /// Float32 components as IEEE half precision.
    fileprivate static func halfPrecision(_ vectors: [Float]) -> [UInt16] {
        guard !vectors.isEmpty else { return [] }
        return [UInt16](unsafeUninitializedCapacity: vectors.count) { halves, initializedCount in
            vectors.withUnsafeBytes { floats in
                var source = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: floats.baseAddress),
                    height: 1,
                    width: vImagePixelCount(vectors.count),
                    rowBytes: vectors.count * MemoryLayout<Float>.size
                )
                var destination = vImage_Buffer(
                    data: halves.baseAddress,
                    height: 1,
                    width: vImagePixelCount(vectors.count),
                    rowBytes: vectors.count * MemoryLayout<UInt16>.size
                )
                vImageConvert_PlanarFtoPlanar16F(&source, &destination, vImage_Flags(kvImageNoFlags))
            }
            initializedCount = vectors.count
        }
    }
}

/// The best `limit` matches seen so far, kept sorted best first. `limit` is
/// small (tens), so an insertion is a short shift and most rows are rejected
/// by one comparison with the current worst kept score.
private struct TopMatches {
    private let limit: Int
    private var hits: [VectorSearchHit] = []

    init(limit: Int) {
        self.limit = limit
        hits.reserveCapacity(limit + 1)
    }

    /// Scores every row of a block of unit vectors against the unit query
    /// with one matrix-vector product; the dot product is the cosine.
    mutating func score(vectors: UnsafePointer<Float>, chunkIDs: [UUID], sourceID: UUID, query: [Float]) {
        let rowCount = chunkIDs.count
        guard rowCount > 0 else { return }
        let scores = [Float](unsafeUninitializedCapacity: rowCount) { buffer, initializedCount in
            vDSP_mmul(
                vectors, 1,
                query, 1,
                buffer.baseAddress!, 1,
                vDSP_Length(rowCount), 1, vDSP_Length(query.count)
            )
            initializedCount = rowCount
        }
        scores.withUnsafeBufferPointer { scores in
            var threshold = hits.count == limit ? hits[limit - 1].cosineSimilarity : -Float.infinity
            for row in 0..<rowCount where scores[row] > threshold {
                insert(VectorSearchHit(chunkID: chunkIDs[row], sourceID: sourceID, cosineSimilarity: scores[row]))
                if hits.count == limit {
                    threshold = hits[limit - 1].cosineSimilarity
                }
            }
        }
    }

    func sorted() -> [VectorSearchHit] {
        hits
    }

    /// Keeps `hits` ordered by score, best first. Equal scores stay in the
    /// order they were seen, which is deterministic (sources in ID order,
    /// rows in stored order).
    private mutating func insert(_ hit: VectorSearchHit) {
        var index = hits.count
        while index > 0, hits[index - 1].cosineSimilarity < hit.cosineSimilarity {
            index -= 1
        }
        hits.insert(hit, at: index)
        if hits.count > limit {
            hits.removeLast()
        }
    }
}

/// Calls `handler` when macOS reports memory pressure, until released.
private final class MemoryPressureObserver: @unchecked Sendable {
    private let source: DispatchSourceMemoryPressure

    init(handler: @escaping @Sendable () -> Void) {
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler(handler: handler)
        source.resume()
    }

    deinit {
        source.cancel()
    }
}
