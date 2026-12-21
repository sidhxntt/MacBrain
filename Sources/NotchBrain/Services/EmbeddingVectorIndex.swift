import Accelerate
import Dispatch
import Foundation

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
/// Vectors are kept in memory as unit-length Float32 blocks per source, for
/// one index identifier at a time. A source is read the first time a search
/// needs it. After that a search costs one small revision query plus one
/// Accelerate matrix-vector product per block: a source whose vectors were
/// only added to (the embedding backfill at work) reads just the new ones,
/// and only a source that had vectors replaced or deleted is read again.
/// Only the sources a search names are scored, and only vectors stored under
/// the identifier it names are ever read.
///
/// Memory is bounded by `Configuration.memoryBudgetBytes`. A source that does
/// not fit is scored straight from the store one page at a time and not kept.
/// The whole cache is also dropped when the system reports memory pressure.
actor EmbeddingVectorIndex {
    struct Configuration: Sendable {
        /// Upper bound on cached vector data. One vector costs
        /// `dimension * 4 + 16` bytes (3,088 at 768 dimensions), so the
        /// default holds about 130,000 vectors of that size.
        var memoryBudgetBytes = 384 * 1_024 * 1_024
        /// Vectors read from the store per request, and the size of one
        /// in-memory block.
        var pageSize = 2_048

        init() {}
    }

    struct Statistics: Equatable, Sendable {
        var cachedVectorCount = 0
        var cachedBytes = 0
        /// Sources read into the cache from scratch.
        var segmentLoads = 0
        /// Times a cached source was brought up to date by reading only the
        /// vectors added since it was loaded.
        var incrementalRefreshes = 0
        /// Searches of a source that had to read it page by page because it
        /// did not fit in the memory budget.
        var streamedSourceScans = 0
        /// Vectors read from the store, in total.
        var vectorsRead = 0
    }

    private struct CacheKey: Equatable {
        let indexIdentifier: String
        let dimension: Int
    }

    private struct Block {
        var chunkIDs: [UUID]
        var vectors: [Float]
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
            if let last = blocks.indices.last, blocks[last].chunkIDs.count + page.chunkIDs.count <= pageSize {
                blocks[last].chunkIDs.append(contentsOf: page.chunkIDs)
                blocks[last].vectors.append(contentsOf: page.vectors)
            } else {
                blocks.append(Block(chunkIDs: page.chunkIDs, vectors: page.vectors))
            }
        }
    }

    private let configuration: Configuration
    private var cacheKey: CacheKey?
    private var segments: [UUID: Segment] = [:]
    private var useCounter: UInt64 = 0
    private var counters = Statistics()
    private var lastSearch: Task<Void, Never>?
    private var memoryPressureObserver: MemoryPressureObserver?

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    static func bytesPerVector(dimension: Int) -> Int {
        dimension * MemoryLayout<Float>.size + MemoryLayout<UUID>.size
    }

    /// The `limit` stored vectors closest to `query` among `sourceIDs` (every
    /// source when `nil`), best first, for vectors stored under
    /// `indexIdentifier` with the query's dimension.
    ///
    /// Searches run one at a time, and each runs to the end even if its caller
    /// is cancelled: a question that gives up while a large source is still
    /// loading leaves that source loaded for the next one.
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
        return try await search.value
    }

    /// Drops every cached vector. The next search reloads what it needs.
    func purge() {
        segments.removeAll()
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
            cacheKey = key
        }
        let bytesPerVector = Self.bytesPerVector(dimension: key.dimension)
        let revisions = try await source.embeddingRevisions()
        // A source that had vectors replaced or deleted is read again when it
        // is next searched; its memory is released now.
        segments = segments.filter { revisions[$0.key]?.removals == $0.value.revision.removals }

        let targets = (sourceIDs ?? Set(revisions.keys)).sorted { $0.uuidString < $1.uuidString }
        let targetSet = Set(targets)
        var best = TopMatches(limit: limit)

        for sourceID in targets {
            guard let revision = revisions[sourceID] else { continue }
            useCounter += 1

            if let cached = segments[sourceID], cached.revision == revision {
                segments[sourceID]?.lastUsed = useCounter
                for block in cached.blocks {
                    best.score(vectors: block.vectors, chunkIDs: block.chunkIDs, sourceID: sourceID, query: unitQuery)
                }
                continue
            }

            let count = try await source.embeddingVectorCount(sourceID: sourceID, indexIdentifier: key.indexIdentifier)
            // What is cached here, if anything, only lacks vectors added since.
            var segment = segments.removeValue(forKey: sourceID) ?? Segment(revision: revision)
            let isRefresh = segment.cursor != nil
            guard makeRoom(for: max(count, segment.rowCount) * bytesPerVector, dimension: key.dimension, keeping: targetSet) else {
                counters.streamedSourceScans += 1
                _ = try await forEachPage(of: sourceID, key: key, after: nil, from: source) { page in
                    best.score(vectors: page.vectors, chunkIDs: page.chunkIDs, sourceID: sourceID, query: unitQuery)
                }
                continue
            }

            // The revision was read before the vectors. A vector written while
            // this runs leaves the segment one revision behind, and the next
            // search continues from `cursor`.
            let pageSize = configuration.pageSize
            let cursor = try await forEachPage(of: sourceID, key: key, after: segment.cursor, from: source) { page in
                segment.append(page, pageSize: pageSize)
            }
            segment.cursor = cursor
            segment.revision = revision
            segment.lastUsed = useCounter
            for block in segment.blocks {
                best.score(vectors: block.vectors, chunkIDs: block.chunkIDs, sourceID: sourceID, query: unitQuery)
            }
            if cacheKey == key, makeRoom(for: segment.rowCount * bytesPerVector, dimension: key.dimension, keeping: targetSet) {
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

    /// Makes `byteCount` fit in the budget by dropping the least recently used
    /// segments the current search does not need. Returns false when it
    /// cannot fit.
    private func makeRoom(for byteCount: Int, dimension: Int, keeping targets: Set<UUID>) -> Bool {
        let budget = configuration.memoryBudgetBytes
        guard byteCount <= budget else { return false }
        var used = cachedBytes(dimension: dimension)
        guard used + byteCount > budget else { return true }
        let bytesPerVector = Self.bytesPerVector(dimension: dimension)
        let evictable = segments
            .filter { !targets.contains($0.key) }
            .sorted { $0.value.lastUsed < $1.value.lastUsed }
        var evicted: [UUID] = []
        for (sourceID, segment) in evictable where used + byteCount > budget {
            used -= segment.rowCount * bytesPerVector
            evicted.append(sourceID)
        }
        guard used + byteCount <= budget else { return false }
        for sourceID in evicted {
            segments[sourceID] = nil
        }
        return true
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
    mutating func score(vectors: [Float], chunkIDs: [UUID], sourceID: UUID, query: [Float]) {
        let rowCount = chunkIDs.count
        guard rowCount > 0, vectors.count == rowCount * query.count else { return }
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
