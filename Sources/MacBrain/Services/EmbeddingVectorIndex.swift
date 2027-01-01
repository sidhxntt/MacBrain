import Accelerate
import Dispatch
import Foundation
import OSLog

/// Where `EmbeddingVectorIndex` reads stored vectors from. The database is the
/// only production conformer; tests and the benchmark supply synthetic ones.
protocol EmbeddingVectorSource: Sendable {
    /// Change counters per source for one index identifier. Sources that have
    /// never had a vector under it, or were removed, are absent.
    func embeddingRevisions(indexIdentifier: String) async throws -> [UUID: EmbeddingRevision]

    /// How many vectors one source has under one index identifier, or slightly
    /// more. Used to size the cache before reading.
    func embeddingVectorCount(sourceID: UUID, indexIdentifier: String) async throws -> Int

    /// The next vectors of one source for one index identifier and dimension.
    ///
    /// Pages come in row-ID order. Row IDs are never reused and a replaced
    /// vector gets a new one, so everything written after the `cursor` of the
    /// last page read is found after it. `cursor` is `nil` for the first page.
    func embeddingVectorPage(
        sourceID: UUID,
        indexIdentifier: String,
        dimension: Int,
        after cursor: Int64?,
        limit: Int
    ) async throws -> EmbeddingVectorPage

    /// The row IDs of one source's vectors under one identifier in
    /// `(after, through]`, ascending, at most `limit`. Reads no vectors.
    func embeddingRowIDs(
        sourceID: UUID,
        indexIdentifier: String,
        after start: Int64?,
        through end: Int64,
        limit: Int
    ) async throws -> [Int64]
}

struct EmbeddingRevision: Equatable, Sendable {
    /// Moves on every insert, update and delete of one of the source's vectors.
    var revision: Int
    /// Moves when a vector was deleted (or moved to another source or
    /// identifier). While it stands still, vectors were only added.
    var removals: Int
    /// Moves when a vector was changed in place, keeping its row ID. The app
    /// replaces a vector by deleting and inserting it, so this is rare.
    var rewrites: Int = 0
}

/// One page of stored vectors: `chunkIDs.count` rows of unit-length
/// components, row after row in `vectors`.
struct EmbeddingVectorPage: Sendable {
    var chunkIDs: [UUID] = []
    /// The row ID of each vector, ascending.
    var rowIDs: [Int64] = []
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
/// Vectors are kept in memory as unit-length blocks per source and index
/// identifier. A source is read the first time a search needs it. After that
/// a search costs one small revision query plus one Accelerate matrix-vector
/// product per block. A changed source is brought up to date in the
/// background while its previous vectors keep answering: vectors added since
/// are read from a cursor, and deleted ones are found by comparing row IDs
/// (no vector is read for that). Only a vector changed in place makes a
/// source be read again from scratch, and the old copy answers meanwhile.
///
/// A search waits at most `Configuration.loadPatience` for sources that are
/// being read, scores every source as soon as it is ready (cached ones
/// first, then loads in order of size, smallest first), and returns what it
/// has at the deadline. The result says which sources were searched, which
/// were still loading, and which were left out by the memory cap. Each
/// source is read by one task at a time, shared by every search that needs
/// it; a search whose caller has gone stops waiting and starts nothing.
///
/// Memory has a hard cap, `Configuration.memoryBudgetBytes`. Components are
/// held as 16-bit floats (half the size of the stored Float32; a block is
/// widened into one reused scratch buffer to be scored, which costs about as
/// much as the product itself and moves a cosine by less than 0.001). When
/// the sources a search names do not all fit, the smallest are kept and the
/// rest are left out of that search, which is logged with counts only;
/// keyword search still covers them. The whole cache is also dropped when the
/// system reports critical memory pressure.
actor EmbeddingVectorIndex {
    struct Configuration: Sendable {
        /// `defaults write com.macbrain.app MacBrain.VectorIndex.memoryLimitMB 1024`
        /// raises (or lowers) the cap without a rebuild.
        static let memoryLimitDefaultsKey = "MacBrain.VectorIndex.memoryLimitMB"

        /// Hard cap on cached vector data. One vector costs
        /// `dimension * 2 + 24` bytes: 536 at 256 dimensions, so the default
        /// 512 MB holds about a million of those (1,560 bytes and about
        /// 344,000 at 768).
        var memoryBudgetBytes = 512 * 1_024 * 1_024
        /// Vectors read from the store per request, and the size of one
        /// in-memory block.
        var pageSize = 2_048
        /// Row IDs read from the store per request when looking for deleted
        /// vectors.
        var rowIDPageSize = 65_536
        /// How long a search waits for sources to be read. Reading several
        /// hundred thousand vectors takes seconds; a search returns what the
        /// sources already in memory give it at this point, and the reads
        /// finish in the background for the next one. Well inside the
        /// responder's 3 s budget for the whole hybrid step, which also
        /// embeds the question.
        var loadPatience: Duration = .milliseconds(1_500)
        /// Drop the whole cache when macOS reports critical memory pressure.
        /// Tests that count loads turn it off: other processes can cause the
        /// event at any time.
        var purgesOnMemoryPressure = true

        init() {}

        init(defaults: UserDefaults) {
            let megabytes = defaults.integer(forKey: Self.memoryLimitDefaultsKey)
            if megabytes > 0 {
                memoryBudgetBytes = megabytes * 1_024 * 1_024
            }
        }
    }

    /// What one search covered. A source in scope with no vectors under the
    /// identifier is in none of the sets.
    struct SearchResult: Equatable, Sendable {
        /// Best first.
        var hits: [VectorSearchHit] = []
        /// The best `groupLimit` hits of each group of sources (`groups`),
        /// best first, from the same scoring pass as `hits`. Empty when the
        /// search was not grouped.
        var groupHits: [String: [VectorSearchHit]] = [:]
        /// Sources whose vectors were scored (possibly a few writes behind
        /// while they were being brought up to date).
        var searchedSourceIDs: Set<UUID> = []
        /// Sources still being read when the search stopped waiting.
        var pendingSourceIDs: Set<UUID> = []
        /// Sources left out because the sources in scope do not fit under
        /// the memory cap together.
        var skippedSourceIDs: Set<UUID> = []
    }

    enum SearchError: Error, Equatable {
        /// The query's dimension differs from that of the vectors already
        /// cached under its identifier: it cannot be compared with them.
        case dimensionMismatch
    }

    struct Statistics: Equatable, Sendable {
        var cachedVectorCount = 0
        var cachedBytes = 0
        /// Sources read into the cache from scratch.
        var segmentLoads = 0
        /// Times a cached source was brought up to date without being read
        /// again: added vectors read from a cursor, deleted ones dropped.
        var incrementalRefreshes = 0
        /// Refreshes that compared row IDs to find deleted vectors.
        var rowIDScans = 0
        /// Times a search scored a source's previous vectors because the
        /// update of that source was not done by the deadline.
        var staleSegmentSearches = 0
        /// Times a source was left out of a search because the sources in
        /// scope did not fit under the memory cap together.
        var skippedSourceSearches = 0
        /// Searches that returned with at least one source still being read.
        var searchesNotWaitedFor = 0
        /// Queries refused because their dimension differs from the cached
        /// vectors of their identifier.
        var rejectedQueries = 0
        /// Reads of a source that failed.
        var loadFailures = 0
        /// Vectors read from the store, in total.
        var vectorsRead = 0
        /// Searches waiting right now for a source to be read.
        var waitingSearches = 0
    }

    private struct SegmentKey: Hashable {
        let indexIdentifier: String
        let dimension: Int
        let sourceID: UUID
    }

    private struct Block {
        var chunkIDs: [UUID]
        /// Ascending.
        var rowIDs: [Int64]
        /// Row after row of IEEE half-precision components.
        var halves: [UInt16]
    }

    private struct Segment {
        var revision: EmbeddingRevision
        var blocks: [Block] = []
        var rowCount = 0
        /// The highest row ID read; where to continue reading added vectors.
        var cursor: Int64?
        var lastUsed: UInt64 = 0

        /// Small pages are merged into the last block, so a source that grows
        /// a few vectors at a time does not end up as thousands of blocks.
        mutating func append(_ page: EmbeddingVectorPage, pageSize: Int) {
            rowCount += page.chunkIDs.count
            let halves = EmbeddingVectorIndex.halfPrecision(page.vectors)
            if let last = blocks.indices.last, blocks[last].chunkIDs.count + page.chunkIDs.count <= pageSize {
                blocks[last].chunkIDs.append(contentsOf: page.chunkIDs)
                blocks[last].rowIDs.append(contentsOf: page.rowIDs)
                blocks[last].halves.append(contentsOf: halves)
            } else {
                blocks.append(Block(chunkIDs: page.chunkIDs, rowIDs: page.rowIDs, halves: halves))
            }
        }

        /// Drops every cached row whose ID is not in `liveRowIDs` (ascending).
        /// Only blocks that lose a row are copied.
        mutating func keepOnly(_ liveRowIDs: [Int64], dimension: Int) {
            var live = 0
            for blockIndex in blocks.indices {
                let rowIDs = blocks[blockIndex].rowIDs
                var kept: [Int] = []
                var lostRow = false
                for (row, rowID) in rowIDs.enumerated() {
                    while live < liveRowIDs.count, liveRowIDs[live] < rowID { live += 1 }
                    if live < liveRowIDs.count, liveRowIDs[live] == rowID {
                        kept.append(row)
                    } else {
                        lostRow = true
                    }
                }
                guard lostRow else { continue }
                let block = blocks[blockIndex]
                var halves: [UInt16] = []
                halves.reserveCapacity(kept.count * dimension)
                for row in kept {
                    halves.append(contentsOf: block.halves[(row * dimension)..<((row + 1) * dimension)])
                }
                blocks[blockIndex] = Block(
                    chunkIDs: kept.map { block.chunkIDs[$0] },
                    rowIDs: kept.map { block.rowIDs[$0] },
                    halves: halves
                )
            }
            blocks.removeAll { $0.chunkIDs.isEmpty }
            rowCount = blocks.reduce(0) { $0 + $1.chunkIDs.count }
        }
    }

    /// What one requested source needs for the current search.
    private struct Plan {
        let key: SegmentKey
        let revision: EmbeddingRevision
        let rowCount: Int
        var sourceID: UUID { key.sourceID }
    }

    private let logger = Logger(subsystem: "com.macbrain.app", category: "vector-index")
    private let configuration: Configuration
    /// Measures `Configuration.loadPatience`.
    private let clock: any SyncClock
    private var segments: [SegmentKey: Segment] = [:]
    /// Sizes of sources that are not cached, so a source too large to keep is
    /// not counted again on every search.
    private var knownCounts: [SegmentKey: (revision: EmbeddingRevision, rowCount: Int)] = [:]
    /// The one task reading each source, and the newest revision a search
    /// asked it to reach.
    private var reads: [SegmentKey: Task<Void, Never>] = [:]
    private var wantedRevisions: [SegmentKey: EmbeddingRevision] = [:]
    /// Searches waiting for a read to finish or their deadline.
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Moves on every purge, so a read that was running does not put back
    /// what the purge released.
    private var purgeGeneration = 0
    private var useCounter: UInt64 = 0
    private var counters = Statistics()
    private var memoryPressureObserver: MemoryPressureObserver?

    init(configuration: Configuration = Configuration(), clock: any SyncClock = ContinuousSyncClock()) {
        self.configuration = configuration
        self.clock = clock
    }

    static func bytesPerVector(dimension: Int) -> Int {
        dimension * MemoryLayout<UInt16>.size + MemoryLayout<UUID>.size + MemoryLayout<Int64>.size
    }

    /// The `limit` stored vectors closest to `query` among `sourceIDs` (every
    /// source when `nil`), best first, for vectors stored under
    /// `indexIdentifier` with the query's dimension, and which sources that
    /// covers.
    ///
    /// With `groups` (source to group name, for example its connector kind)
    /// the same pass also keeps the `groupLimit` closest vectors of each
    /// group (`SearchResult.groupHits`), so a small group is not left out
    /// only because a large one fills `hits`. A source missing from `groups`
    /// is in no group.
    ///
    /// Sources already in memory are scored at once. Sources being read are
    /// waited for until `Configuration.loadPatience` has passed or the caller
    /// is cancelled, then the search returns what it has; the reads go on for
    /// the next search.
    ///
    /// `revisions`, when given, are the source's change counters for
    /// `indexIdentifier` read by the caller a moment before (a search that
    /// read them while its question was embedded); otherwise they are read
    /// from `source` first. A source cached at a later revision is current
    /// for the search either way.
    func nearest(
        to query: [Float],
        indexIdentifier: String,
        sourceIDs: Set<UUID>?,
        limit: Int,
        groups: [UUID: String] = [:],
        groupLimit: Int = 0,
        revisions knownRevisions: [UUID: EmbeddingRevision]? = nil,
        from source: any EmbeddingVectorSource
    ) async throws -> SearchResult {
        guard limit > 0, !query.isEmpty, sourceIDs?.isEmpty != true else { return SearchResult() }
        let unitQuery = EmbeddingVectorCodec.normalized(query)
        guard unitQuery.contains(where: { $0 != 0 }) else { return SearchResult() }
        let dimension = unitQuery.count
        // A query of another size than what is cached for its identifier was
        // not made the way those vectors were. Refuse it before anything is
        // read or released.
        if segments.contains(where: { $0.key.indexIdentifier == indexIdentifier && $0.key.dimension != dimension && $0.value.rowCount > 0 }) {
            counters.rejectedQueries += 1
            logger.notice("Vector search refused a query whose dimension differs from the cached vectors of its index")
            throw SearchError.dimensionMismatch
        }
        guard !Task.isCancelled else { return SearchResult() }
        let deadline = clock.now() + configuration.loadPatience

        let revisions: [UUID: EmbeddingRevision]
        if let knownRevisions {
            revisions = knownRevisions
        } else {
            revisions = try await source.embeddingRevisions(indexIdentifier: indexIdentifier)
        }
        // A source with no counters has no vectors under this identifier any
        // more (removed, or its vectors were all replaced).
        for key in segments.keys where key.indexIdentifier == indexIdentifier && revisions[key.sourceID] == nil {
            segments[key] = nil
        }
        knownCounts = knownCounts.filter { revisions[$0.key.sourceID] == $0.value.revision || $0.key.indexIdentifier != indexIdentifier }

        // What each source in scope holds. Sources in ID order, so that
        // equal scores come out in a fixed order.
        let inScope = (sourceIDs ?? Set(revisions.keys))
            .filter { revisions[$0] != nil }
            .sorted { $0.uuidString < $1.uuidString }
        var plans: [Plan] = []
        for sourceID in inScope {
            guard let revision = revisions[sourceID] else { continue }
            let key = SegmentKey(indexIdentifier: indexIdentifier, dimension: dimension, sourceID: sourceID)
            if let cached = segments[key], cached.revision == revision {
                plans.append(Plan(key: key, revision: revision, rowCount: cached.rowCount))
            } else if let known = knownCounts[key], known.revision == revision {
                plans.append(Plan(key: key, revision: revision, rowCount: known.rowCount))
            } else {
                let count = try await source.embeddingVectorCount(sourceID: sourceID, indexIdentifier: indexIdentifier)
                knownCounts[key] = (revision, count)
                plans.append(Plan(key: key, revision: revision, rowCount: max(count, segments[key]?.rowCount ?? 0)))
            }
        }

        // The hard cap. Smallest sources first, so that one huge source
        // cannot push every other one out of a search.
        let bytesPerVector = Self.bytesPerVector(dimension: dimension)
        let budget = configuration.memoryBudgetBytes
        var admitted: [Plan] = []
        var admittedBytes = 0
        var skipped: Set<UUID> = []
        var skippedVectorCount = 0
        for plan in plans.sorted(by: { ($0.rowCount, $0.sourceID.uuidString) < ($1.rowCount, $1.sourceID.uuidString) }) {
            let bytes = plan.rowCount * bytesPerVector
            if admittedBytes + bytes <= budget {
                admitted.append(plan)
                admittedBytes += bytes
            } else {
                skipped.insert(plan.sourceID)
                skippedVectorCount += plan.rowCount
                segments[plan.key] = nil
            }
        }
        if !skipped.isEmpty {
            counters.skippedSourceSearches += skipped.count
            // Counts only: no source names, no text.
            logger.notice(
                "Vector search left out sources over the memory cap: skipped_sources \(skipped.count, privacy: .public), skipped_vectors \(skippedVectorCount, privacy: .public), searched_sources \(admitted.count, privacy: .public), cap_mb \(budget / 1_048_576, privacy: .public)"
            )
        }
        // Make room among what is cached for sources outside this search,
        // least recently used first.
        let admittedKeys = Set(admitted.map(\.key))
        var otherBytes = cachedBytes(excluding: admittedKeys)
        for (key, segment) in segments.filter({ !admittedKeys.contains($0.key) }).sorted(by: { $0.value.lastUsed < $1.value.lastUsed })
        where admittedBytes + otherBytes > budget {
            otherBytes -= segment.rowCount * Self.bytesPerVector(dimension: key.dimension)
            segments[key] = nil
        }

        // Start (or join) a read for every source that is not current, the
        // smallest first.
        useCounter += 1
        for plan in admitted {
            segments[plan.key]?.lastUsed = useCounter
            // Counters only grow while a source exists, so a cached copy at
            // this revision or later is current for this search.
            guard (segments[plan.key]?.revision.revision ?? Int.min) < plan.revision.revision else { continue }
            if let wanted = wantedRevisions[plan.key], wanted.revision >= plan.revision.revision {
                // Already asked for, or for something newer.
            } else {
                wantedRevisions[plan.key] = plan.revision
            }
            startReadIfIdle(plan.key, from: source)
        }

        // Score each source as soon as it is current, until the deadline.
        let sourceRank = Dictionary(uniqueKeysWithValues: inScope.enumerated().map { ($1, $0) })
        var best = TopMatches(limit: limit)
        var bestByGroup: [String: TopMatches] = [:]
        if groupLimit > 0 {
            for name in Set(admitted.compactMap { groups[$0.sourceID] }) {
                bestByGroup[name] = TopMatches(limit: groupLimit)
            }
        }
        var scratch: [Float] = []
        var searched: Set<UUID> = []
        func scoreCurrentSources() {
            for plan in admitted where !searched.contains(plan.sourceID) {
                guard let segment = segments[plan.key], segment.revision.revision >= plan.revision.revision else { continue }
                Self.score(segment, sourceID: plan.sourceID, rank: sourceRank[plan.sourceID] ?? 0, query: unitQuery, scratch: &scratch, into: &best, group: groups[plan.sourceID], of: &bestByGroup)
                searched.insert(plan.sourceID)
            }
        }
        scoreCurrentSources()
        while searched.count < admitted.count,
              !Task.isCancelled,
              clock.now() < deadline,
              admitted.contains(where: { !searched.contains($0.sourceID) && reads[$0.key] != nil }) {
            await waitForProgress(until: deadline)
            scoreCurrentSources()
        }

        // Out of time: a source being brought up to date answers with the
        // vectors it had; a source never read is pending.
        var pending: Set<UUID> = []
        for plan in admitted where !searched.contains(plan.sourceID) {
            if let segment = segments[plan.key] {
                Self.score(segment, sourceID: plan.sourceID, rank: sourceRank[plan.sourceID] ?? 0, query: unitQuery, scratch: &scratch, into: &best, group: groups[plan.sourceID], of: &bestByGroup)
                searched.insert(plan.sourceID)
                counters.staleSegmentSearches += 1
            } else {
                pending.insert(plan.sourceID)
            }
        }
        if !pending.isEmpty, !Task.isCancelled {
            counters.searchesNotWaitedFor += 1
            logger.notice(
                "Vector search returned before every source was read: searched_sources \(searched.count, privacy: .public), pending_sources \(pending.count, privacy: .public)"
            )
        }
        return SearchResult(
            hits: best.sorted(),
            groupHits: bestByGroup.mapValues { $0.sorted() },
            searchedSourceIDs: searched,
            pendingSourceIDs: pending,
            skippedSourceIDs: skipped
        )
    }

    /// Drops every cached vector. The next search reloads what it needs.
    func purge() {
        segments.removeAll()
        knownCounts.removeAll()
        purgeGeneration += 1
    }

    /// Drops everything cached for a removed source.
    func forget(sourceID: UUID) {
        for key in segments.keys where key.sourceID == sourceID {
            segments[key] = nil
        }
        knownCounts = knownCounts.filter { $0.key.sourceID != sourceID }
        wantedRevisions = wantedRevisions.filter { $0.key.sourceID != sourceID }
    }

    /// Returns once no source is being read.
    func waitUntilIdle() async {
        while let read = reads.values.first {
            await read.value
        }
    }

    func statistics() -> Statistics {
        var statistics = counters
        statistics.cachedVectorCount = segments.values.reduce(0) { $0 + $1.rowCount }
        statistics.cachedBytes = cachedBytes(excluding: [])
        statistics.waitingSearches = waiters.count
        return statistics
    }

    private func cachedBytes(excluding keys: Set<SegmentKey>) -> Int {
        segments.reduce(0) { total, entry in
            keys.contains(entry.key) ? total : total + entry.value.rowCount * Self.bytesPerVector(dimension: entry.key.dimension)
        }
    }

    // MARK: Reading sources

    private func startReadIfIdle(_ key: SegmentKey, from source: any EmbeddingVectorSource) {
        guard reads[key] == nil else { return }
        reads[key] = Task { await self.readUntilCurrent(key, from: source) }
    }

    /// Brings one source to the newest revision asked for, as often as
    /// searches ask for a newer one while it runs.
    private func readUntilCurrent(_ key: SegmentKey, from source: any EmbeddingVectorSource) async {
        while let target = wantedRevisions[key] {
            do {
                try await read(key, to: target, from: source)
            } catch {
                counters.loadFailures += 1
                logger.notice("Reading stored vectors for one source failed; it stays out of vector search until the next try")
                wantedRevisions[key] = nil
                break
            }
            if wantedRevisions[key] == target {
                wantedRevisions[key] = nil
            }
            wakeWaiters()
        }
        reads[key] = nil
        wakeWaiters()
    }

    /// One update of one source. The cached copy keeps answering searches
    /// until the new one replaces it.
    private func read(_ key: SegmentKey, to target: EmbeddingRevision, from source: any EmbeddingVectorSource) async throws {
        let generation = purgeGeneration
        var segment: Segment
        let isRefresh: Bool
        if let cached = segments[key], cached.revision.rewrites == target.rewrites {
            segment = cached
            isRefresh = true
            if cached.revision.removals != target.removals, let cursor = cached.cursor {
                // Vectors were deleted: keep the rows whose IDs are still
                // stored. Added vectors all have IDs after the cursor.
                var liveRowIDs: [Int64] = []
                var after: Int64?
                while true {
                    let page = try await source.embeddingRowIDs(
                        sourceID: key.sourceID,
                        indexIdentifier: key.indexIdentifier,
                        after: after,
                        through: cursor,
                        limit: configuration.rowIDPageSize
                    )
                    liveRowIDs.append(contentsOf: page)
                    guard page.count == configuration.rowIDPageSize, let last = page.last else { break }
                    after = last
                }
                segment.keepOnly(liveRowIDs, dimension: key.dimension)
                counters.rowIDScans += 1
            }
        } else {
            // Never read, or changed in place: read from scratch.
            segment = Segment(revision: target)
            isRefresh = false
        }
        // The revision was read before the vectors: a vector written while
        // this runs leaves the segment one revision behind, and the next
        // search continues from the cursor.
        let pageSize = configuration.pageSize
        segment.cursor = try await forEachPage(of: key, after: segment.cursor, from: source) { page in
            segment.append(page, pageSize: pageSize)
        }
        segment.revision = target
        segment.lastUsed = segments[key]?.lastUsed ?? useCounter
        knownCounts[key] = nil
        guard generation == purgeGeneration else { return }
        let bytes = segment.rowCount * Self.bytesPerVector(dimension: key.dimension)
        guard cachedBytes(excluding: [key]) + bytes <= configuration.memoryBudgetBytes else {
            segments[key] = nil
            knownCounts[key] = (target, segment.rowCount)
            return
        }
        segments[key] = segment
        if isRefresh {
            counters.incrementalRefreshes += 1
        } else {
            counters.segmentLoads += 1
        }
        observeMemoryPressure()
    }

    /// Reads a source's vectors after `start` page by page. Returns the
    /// cursor of the last vector read.
    private func forEachPage(
        of key: SegmentKey,
        after start: Int64?,
        from source: any EmbeddingVectorSource,
        _ body: (EmbeddingVectorPage) -> Void
    ) async throws -> Int64? {
        var cursor = start
        while true {
            let page = try await source.embeddingVectorPage(
                sourceID: key.sourceID,
                indexIdentifier: key.indexIdentifier,
                dimension: key.dimension,
                after: cursor,
                limit: configuration.pageSize
            )
            if !page.chunkIDs.isEmpty,
               page.vectors.count == page.chunkIDs.count * key.dimension,
               page.rowIDs.count == page.chunkIDs.count {
                counters.vectorsRead += page.chunkIDs.count
                body(page)
            }
            guard page.hasMore, let next = page.cursor, next != cursor else {
                return page.cursor ?? cursor
            }
            cursor = next
        }
    }

    // MARK: Waiting

    /// Suspends until a read finishes, `deadline` passes, or the calling
    /// task is cancelled, whichever comes first.
    private func waitForProgress(until deadline: Duration) async {
        let id = UUID()
        var timer: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters[id] = continuation
                timer = Task { [weak self, clock] in
                    try? await clock.sleep(until: deadline)
                    await self?.wake(id)
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.wake(id) }
        }
        timer?.cancel()
    }

    private func wake(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func wakeWaiters() {
        let waiting = waiters
        waiters.removeAll()
        for continuation in waiting.values {
            continuation.resume()
        }
    }

    private func observeMemoryPressure() {
        guard configuration.purgesOnMemoryPressure, memoryPressureObserver == nil else { return }
        memoryPressureObserver = MemoryPressureObserver { [weak self] in
            Task { await self?.purge() }
        }
    }

    /// Scores every vector of a segment: each block is widened to Float32 in
    /// `scratch` and multiplied with the query in one call. The scores are
    /// offered to `best` and, when the source is in a group, to that group's
    /// matches too.
    private static func score(
        _ segment: Segment,
        sourceID: UUID,
        rank: Int,
        query: [Float],
        scratch: inout [Float],
        into best: inout TopMatches,
        group: String?,
        of bestByGroup: inout [String: TopMatches]
    ) {
        // The group's matches are taken out while the segment is scored, so
        // they are changed in place.
        var groupMatches = group.flatMap { bestByGroup.removeValue(forKey: $0) }
        defer {
            if let group, let groupMatches { bestByGroup[group] = groupMatches }
        }
        var rowOffset = 0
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
            let scores = scratch.withUnsafeBufferPointer { floats in
                TopMatches.cosines(vectors: floats.baseAddress!, rowCount: block.chunkIDs.count, query: query)
            }
            if groupMatches != nil {
                TopMatches.consider(scores, chunkIDs: block.chunkIDs, sourceID: sourceID, order: (rank, rowOffset), into: &best, and: &groupMatches!)
            } else {
                best.consider(scores, chunkIDs: block.chunkIDs, sourceID: sourceID, order: (rank, rowOffset))
            }
            rowOffset += block.chunkIDs.count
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
/// by one comparison with the current worst kept score. Equal scores are
/// ordered by source (in ID order) and then by stored order, whatever order
/// the sources were scored in.
private struct TopMatches {
    private let limit: Int
    private var hits: [VectorSearchHit] = []
    private var orders: [(source: Int, row: Int)] = []

    init(limit: Int) {
        self.limit = limit
        hits.reserveCapacity(limit + 1)
        orders.reserveCapacity(limit + 1)
    }

    /// Scores every row of a block of unit vectors against the unit query
    /// with one matrix-vector product; the dot product is the cosine.
    static func cosines(vectors: UnsafePointer<Float>, rowCount: Int, query: [Float]) -> [Float] {
        guard rowCount > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: rowCount) { buffer, initializedCount in
            vDSP_mmul(
                vectors, 1,
                query, 1,
                buffer.baseAddress!, 1,
                vDSP_Length(rowCount), 1, vDSP_Length(query.count)
            )
            initializedCount = rowCount
        }
    }

    /// Keeps the rows of a block whose cosines (`scores`, one per chunk) are
    /// among the best seen so far.
    mutating func consider(
        _ scores: [Float],
        chunkIDs: [UUID],
        sourceID: UUID,
        order: (source: Int, firstRow: Int)
    ) {
        let rowCount = min(chunkIDs.count, scores.count)
        guard rowCount > 0 else { return }
        scores.withUnsafeBufferPointer { scores in
            var threshold = hits.count == limit ? hits[limit - 1].cosineSimilarity : -Float.infinity
            for row in 0..<rowCount where scores[row] >= threshold {
                insert(
                    VectorSearchHit(chunkID: chunkIDs[row], sourceID: sourceID, cosineSimilarity: scores[row]),
                    order: (order.source, order.firstRow + row)
                )
                if hits.count == limit {
                    threshold = hits[limit - 1].cosineSimilarity
                }
            }
        }
    }

    /// Offers a block's scores to `best` and to `group` in one pass over
    /// the rows, as `consider` offers them to each: a row below both
    /// current worst kept scores is rejected with one comparison.
    static func consider(
        _ scores: [Float],
        chunkIDs: [UUID],
        sourceID: UUID,
        order: (source: Int, firstRow: Int),
        into best: inout TopMatches,
        and group: inout TopMatches
    ) {
        let rowCount = min(chunkIDs.count, scores.count)
        guard rowCount > 0 else { return }
        scores.withUnsafeBufferPointer { scores in
            var bestThreshold = best.threshold
            var groupThreshold = group.threshold
            var threshold = min(bestThreshold, groupThreshold)
            for row in 0..<rowCount where scores[row] >= threshold {
                let hit = VectorSearchHit(chunkID: chunkIDs[row], sourceID: sourceID, cosineSimilarity: scores[row])
                let rowOrder = (order.source, order.firstRow + row)
                if scores[row] >= bestThreshold {
                    best.insert(hit, order: rowOrder)
                    bestThreshold = best.threshold
                }
                if scores[row] >= groupThreshold {
                    group.insert(hit, order: rowOrder)
                    groupThreshold = group.threshold
                }
                threshold = min(bestThreshold, groupThreshold)
            }
        }
    }

    /// The worst kept score once `limit` are kept; until then every score
    /// is kept.
    private var threshold: Float {
        hits.count == limit ? hits[limit - 1].cosineSimilarity : -Float.infinity
    }

    func sorted() -> [VectorSearchHit] {
        hits
    }

    private mutating func insert(_ hit: VectorSearchHit, order: (source: Int, row: Int)) {
        var index = hits.count
        while index > 0, Self.precedes(hit.cosineSimilarity, order, hits[index - 1].cosineSimilarity, orders[index - 1]) {
            index -= 1
        }
        guard index < limit else { return }
        hits.insert(hit, at: index)
        orders.insert(order, at: index)
        if hits.count > limit {
            hits.removeLast()
            orders.removeLast()
        }
    }

    private static func precedes(
        _ score: Float, _ order: (source: Int, row: Int),
        _ other: Float, _ otherOrder: (source: Int, row: Int)
    ) -> Bool {
        if score != other { return score > other }
        return order < otherOrder
    }
}

/// Calls `handler` when macOS reports memory pressure, until released.
private final class MemoryPressureObserver: @unchecked Sendable {
    private let source: DispatchSourceMemoryPressure

    init(handler: @escaping @Sendable () -> Void) {
        source = DispatchSource.makeMemoryPressureSource(
            // Critical only: a warning comes often on a busy Mac, and
            // reading a large source again costs seconds of semantic search.
            eventMask: [.critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler(handler: handler)
        source.resume()
    }

    deinit {
        source.cancel()
    }
}
