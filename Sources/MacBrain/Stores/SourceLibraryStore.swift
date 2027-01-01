import Combine
import Foundation

@MainActor
final class SourceLibraryStore: ObservableObject {
    private static let automaticRefreshInterval: Duration = .seconds(300)
    @Published private(set) var records: [ConnectorRecord] = []
    /// Whether `records` was read, so that empty means nothing is connected.
    private(set) var hasLoaded = false
    @Published private(set) var indexHealthBySourceID: [UUID: ConnectorIndexHealth] = [:]
    @Published private(set) var syncActivity: [SourceSyncActivity] = []
    @Published private(set) var nextAutomaticRefresh: Date?
    /// How often connected sources are synced by themselves; `nil` is only
    /// when the user asks.
    @Published private(set) var automaticSyncInterval: Duration? = automaticRefreshInterval
    /// Syncing by itself and indexing wait, for example for the charger.
    @Published private(set) var isAutomaticWorkPaused = false
    private var automaticWorkHasStarted = false
    @Published var alertMessage: String?
    @Published private var syncingRecordIDs = Set<UUID>()
    @Published private var syncingKinds = Set<SourceConnectorKind>()
    /// True while a background pass is embedding. It is separate from the
    /// sync state on purpose: a source is usable (and can be synced again) as
    /// soon as its commit is verified, however long its vectors take.
    @Published private(set) var isBuildingSemanticIndex = false
    /// How often the coverage counts are re-read while a pass is embedding.
    var embeddingProgressRefreshInterval: Duration = .seconds(2)
    /// Waits out a failure cooldown before the retry pass. Replaced in tests.
    var indexingRetrySleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// The one background indexing task. A pass requested while it runs sets
    /// `indexingPassIsRequested` instead of parking another task behind it.
    private var indexingTask: Task<Void, Never>?
    private var indexingPassIsRequested = false
    /// The last full coverage count, and the job coordinator's embedded-chunk
    /// counters read with it. Progress during a pass is this baseline plus
    /// what the counters have gained since, so it needs no index-wide query.
    private var embeddingCoverageBaseline: [UUID: EmbeddingCoverage] = [:]
    private var embeddedChunkCountsAtBaseline: [UUID: Int] = [:]
    private var embeddingProgressTask: Task<Void, Never>?
    private var indexingRetryTask: Task<Void, Never>?
    private var indexingRetriesAreStopped = false
    private var automaticRefreshStartTask: Task<Void, Never>?
    private var refreshScheduler: ConnectorRefreshScheduler?
    private var indexingProvider: (any InferenceProvider)?
    private var selectedEmbeddingModel: (() -> String)?
    private var isEmbeddingModelMissing: () -> Bool = { false }

    let repository: LocalSourceRepository
    private let coordinator: LocalSourceCoordinator
    private let browserProfileCatalog: BrowserProfileCatalog
    private let accessChecker: any SourceAccessChecking

    init(
        repository: LocalSourceRepository = LocalSourceRepository(),
        coordinator: LocalSourceCoordinator? = nil,
        browserProfileCatalog: BrowserProfileCatalog = BrowserProfileCatalog(),
        database: MacBrainDatabase? = nil,
        accessChecker: any SourceAccessChecking = SystemSourceAccessChecker()
    ) {
        self.accessChecker = accessChecker
        self.repository = repository
        let jobs = database ?? (try? MacBrainDatabase())
        self.coordinator = coordinator ?? LocalSourceCoordinator(
            repository: repository,
            indexingJobs: jobs.map { IndexingJobCoordinator(database: $0) }
        )
        self.browserProfileCatalog = browserProfileCatalog
    }

    deinit {
        automaticRefreshStartTask?.cancel()
    }

    func reload() async {
        async let loadedRecords = coordinator.records()
        // Health carries embedding coverage (counts only) once the embedding
        // model is known, so the source list shows how much is vector-indexed.
        let embeddingModel = selectedEmbeddingModel?()
        async let loadedHealth = repository.sourceHealth(embeddingModel: embeddingModel)
        let (newRecords, health) = await (loadedRecords, loadedHealth)
        // Read after the count: a batch stored in between is then missing from
        // the progress shown until the next count, never counted twice.
        let embeddedChunkCounts = await coordinator.indexingEmbeddedChunkCounts()
        hasLoaded = true
        records = newRecords
        indexHealthBySourceID = health
        embeddingCoverageBaseline = health.compactMapValues(\.embeddingCoverage)
        embeddedChunkCountsAtBaseline = embeddedChunkCounts
    }

    /// The reload used several times a second while a source syncs. It leaves
    /// the coverage counts as they are instead of counting the index each time.
    /// One still reading when the sync of `recordID` ends is dropped: it would
    /// put the state of the running sync over the reload that follows it.
    private func reloadKeepingEmbeddingCoverage(whileSyncing recordID: UUID) async {
        async let loadedRecords = coordinator.records()
        var health = await repository.sourceHealth()
        let newRecords = await loadedRecords
        guard syncingRecordIDs.contains(recordID), !Task.isCancelled else { return }
        for (sourceID, current) in indexHealthBySourceID {
            health[sourceID]?.embeddingCoverage = current.embeddingCoverage
        }
        records = newRecords
        indexHealthBySourceID = health
    }

    /// Shows made-up sources. For tests of what is drawn from them.
    func show(_ records: [ConnectorRecord], health: [UUID: ConnectorIndexHealth]) {
        self.records = records
        indexHealthBySourceID = health
        hasLoaded = true
    }

    /// Returns once every background indexing pass this store started has
    /// ended. The app never waits for this; tests do.
    func waitForBackgroundIndexing() async {
        while let task = indexingTask {
            await task.value
        }
    }

    func processQueuedIndexing(using provider: any InferenceProvider, embeddingModel: String) async {
        _ = await coordinator.processQueuedIndexing(using: provider, embeddingModel: embeddingModel)
    }

    func configureAutomaticIndexing(
        using provider: any InferenceProvider,
        selectedEmbeddingModel: @escaping () -> String,
        isEmbeddingModelMissing: @escaping () -> Bool = { false }
    ) {
        self.isEmbeddingModelMissing = isEmbeddingModelMissing
        indexingProvider = provider
        self.selectedEmbeddingModel = selectedEmbeddingModel
    }

    /// Before `startAutomaticRefresh` this only sets what it starts with.
    func setAutomaticSync(every interval: Duration?, isPaused: Bool) async {
        guard interval != automaticSyncInterval || isPaused != isAutomaticWorkPaused else { return }
        let resumes = isAutomaticWorkPaused && !isPaused
        automaticSyncInterval = interval
        isAutomaticWorkPaused = isPaused
        guard automaticWorkHasStarted else { return }
        let scheduler = refreshScheduler
        refreshScheduler = nil
        nextAutomaticRefresh = nil
        await scheduler?.stop()
        if isPaused {
            stopIndexingRetries()
            await coordinator.cancelQueuedIndexing()
            await reload()
        } else if resumes {
            await startAutomaticRefreshAndWait()
        } else if interval != nil {
            await refreshSchedulerInstance().start()
            await refreshConnectedSourcesIfDue()
        } else {
            await reload()
        }
    }

    private func announceFirstRefresh() {
        guard automaticSyncInterval != nil, !isAutomaticWorkPaused else { return }
        nextAutomaticRefresh = .now.addingTimeInterval(Self.automaticRefreshInterval.timeInterval)
    }

    func startAutomaticRefresh() {
        indexingRetriesAreStopped = false
        automaticRefreshStartTask?.cancel()
        announceFirstRefresh()
        automaticRefreshStartTask = Task { [weak self] in
            await self?.startAutomaticRefreshAfterRecovery()
        }
    }

    func startAutomaticRefreshAndWait() async {
        indexingRetriesAreStopped = false
        automaticRefreshStartTask?.cancel()
        automaticRefreshStartTask = nil
        announceFirstRefresh()
        await startAutomaticRefreshAfterRecovery()
    }

    func stopAutomaticRefresh() {
        automaticWorkHasStarted = false
        stopIndexingRetries()
        automaticRefreshStartTask?.cancel()
        automaticRefreshStartTask = nil
        let scheduler = refreshScheduler
        refreshScheduler = nil
        nextAutomaticRefresh = nil
        Task { [coordinator] in
            await scheduler?.stop()
            await coordinator.cancelQueuedIndexing()
        }
    }

    func stopAutomaticRefreshAndWait() async {
        automaticWorkHasStarted = false
        stopIndexingRetries()
        automaticRefreshStartTask?.cancel()
        automaticRefreshStartTask = nil
        let scheduler = refreshScheduler
        refreshScheduler = nil
        nextAutomaticRefresh = nil
        await scheduler?.stop()
        await coordinator.cancelQueuedIndexing()
    }

    func refreshConnectedSourcesNow() async {
        await reload()
        let candidates = records.filter {
            ($0.status == .ready || $0.status == .failed || $0.status == .syncing)
                && !syncingRecordIDs.contains($0.id)
        }
        await refresh(candidates)
    }

    func refreshConnectedSourcesIfDue(referenceDate: Date = .now) async {
        await refreshSchedulerInstance().runDueRefresh(referenceDate: referenceDate)
        startBackgroundIndexing()
        await reload()
    }

    /// A source can retain the permission-needed status after the user changes a
    /// macOS privacy setting. Retry those explicitly connected sources once at
    /// startup so the new grant takes effect without requiring a manual menu action.
    func retryAuthorizationNeededSources() async {
        await reload()
        let candidates = records.filter { $0.status == .needsAuthorization && !syncingRecordIDs.contains($0.id) }
        await refresh(candidates)
    }

    /// Connects a source as soon as its access is allowed in System Settings,
    /// also while that is still in front. Ends with the view that shows it.
    ///
    /// Only a source macOS was seen to refuse is tried, and once: for some it
    /// cannot be asked without trying, and trying those again and again would
    /// keep reading them.
    func watchForAllowedAccess(every interval: Duration = .seconds(2)) async {
        var refused = Set<UUID>()
        while !Task.isCancelled {
            let waiting = records.filter { $0.status == .needsAuthorization && !syncingRecordIDs.contains($0.id) }
            let checker = accessChecker
            let stillRefused = await Task.detached {
                Set(waiting.filter(checker.isAccessRefused).map(\.id))
            }.value
            let allowed = waiting.filter { refused.contains($0.id) && !stillRefused.contains($0.id) }
            refused = stillRefused
            await refresh(allowed)
            try? await Task.sleep(for: interval)
        }
    }

    func isSyncing(kind: SourceConnectorKind) -> Bool {
        syncingKinds.contains(kind)
    }

    func isSyncing(_ record: ConnectorRecord) -> Bool {
        syncingRecordIDs.contains(record.id)
    }

    func addAndSync(kind: SourceConnectorKind, displayName: String, configuration: SourceConnectorConfiguration) {
        guard !syncingKinds.contains(kind) else { return }
        syncingKinds.insert(kind)
        alertMessage = nil

        Task {
            var recordID: UUID?
            do {
                let record = try await self.coordinator.create(
                    kind: kind,
                    displayName: displayName,
                    configuration: configuration
                )
                recordID = record.id
                self.syncingRecordIDs.insert(record.id)
                // Show confirmed sources immediately, including their syncing state.
                await self.reload()
                if let index = self.records.firstIndex(where: { $0.id == record.id }) {
                    self.records[index].status = .syncing
                    self.records[index].lastError = nil
                }
                let refreshTask = Task {
                    await self.refreshWhileSyncing(recordID: record.id)
                }
                defer { refreshTask.cancel() }
                _ = try await self.coordinator.sync(id: record.id)
                // The source is searchable from here. Its vectors are built in
                // the background and never hold the syncing state.
                self.startBackgroundIndexing()
            } catch {
                self.alertMessage = error.localizedDescription
                if let recordID, let record = await self.record(id: recordID) {
                    self.appendActivity(for: record, state: .needsAttention, detail: self.activityDetail(for: error))
                }
            }
            if let recordID {
                self.syncingRecordIDs.remove(recordID)
            }
            self.syncingKinds.remove(kind)
            await self.reload()
        }
    }

    /// Browser Profiles is one explicit consent action. It discovers only known local
    /// profile roots, then keeps every resulting source in the normal refresh loop.
    func connectInstalledBrowserProfiles() {
        let kind = SourceConnectorKind.browserProfile
        guard !syncingKinds.contains(kind) else { return }
        syncingKinds.insert(kind)
        alertMessage = nil

        let profiles: [DetectedBrowserProfile]
        do {
            profiles = try browserProfileCatalog.detectedProfiles().filter { $0.browserKind != nil }
        } catch {
            syncingKinds.remove(kind)
            alertMessage = "MacBrain could not inspect local browser profiles."
            return
        }

        guard !profiles.isEmpty else {
            syncingKinds.remove(kind)
            alertMessage = "No supported browser profiles were found on this Mac."
            return
        }

        Task {
            await self.reload()
            var recordsToSync: [ConnectorRecord] = []
            for profile in profiles {
                guard let browser = profile.browserKind else { continue }
                let existing = self.records.first {
                    $0.kind == .browserProfile
                        && $0.configuration.browserKind == browser
                        && $0.configuration.localPath == profile.profileURL.path
                }

                if let existing {
                    recordsToSync.append(existing)
                    continue
                }

                do {
                    let record = try await self.coordinator.create(
                        kind: .browserProfile,
                        displayName: "\(profile.browserDisplayName) · \(profile.profileDisplayName)",
                        configuration: SourceConnectorConfiguration(
                            localPath: profile.profileURL.path,
                            browserKind: browser,
                            browserDisplayName: profile.browserDisplayName,
                            browserProfileName: profile.profileDisplayName
                        )
                    )
                    await self.reload()
                    recordsToSync.append(record)
                } catch {
                    self.alertMessage = error.localizedDescription
                }
            }
            await self.syncBrowserProfiles(recordsToSync)
            self.syncingKinds.remove(kind)
            await self.reload()
        }
    }

    func sync(_ record: ConnectorRecord) {
        perform(for: record.id) { _ = try await self.coordinator.sync(id: record.id) }
    }

    func pause(_ record: ConnectorRecord) {
        Task {
            do {
                try await self.coordinator.pause(id: record.id)
            } catch {
                self.alertMessage = error.localizedDescription
            }
            await self.reload()
        }
    }

    func setIncludesLinkedWorktrees(_ includes: Bool, for record: ConnectorRecord) {
        perform(for: record.id) {
            try await self.coordinator.setIncludesLinkedWorktrees(includes, id: record.id)
            _ = try await self.coordinator.sync(id: record.id)
        }
    }

    func resume(_ record: ConnectorRecord) {
        perform(for: record.id) {
            try await self.coordinator.resume(id: record.id)
            _ = try await self.coordinator.sync(id: record.id)
        }
    }

    func delete(_ record: ConnectorRecord) {
        // Deletion must never be blocked by an in-flight sync. The coordinator and
        // repository prevent that sync from restoring this record after removal.
        syncingRecordIDs.remove(record.id)
        alertMessage = nil
        records.removeAll { $0.id == record.id }

        Task {
            do {
                try await self.coordinator.remove(id: record.id)
            } catch {
                self.alertMessage = error.localizedDescription
            }
            await self.reload()
        }
    }

    private func perform(for recordID: UUID, _ operation: @escaping @Sendable () async throws -> Void) {
        guard !syncingRecordIDs.contains(recordID) else { return }
        syncingRecordIDs.insert(recordID)
        alertMessage = nil
        Task {
            let refreshTask = Task {
                await self.refreshWhileSyncing(recordID: recordID)
            }
            defer { refreshTask.cancel() }
            do {
                try await operation()
                // A manual sync or resume commits a generation too.
                self.startBackgroundIndexing()
            } catch is PreviousSyncStillStopping {
                // Not a problem with the source: its earlier sync is still
                // unwinding, and the next refresh tries again.
                if let record = await self.record(id: recordID) {
                    self.appendActivity(for: record, state: .syncing, detail: Self.previousSyncStillStoppingDetail)
                }
            } catch {
                self.alertMessage = error.localizedDescription
                if let record = await self.record(id: recordID) {
                    self.appendActivity(for: record, state: .needsAttention, detail: self.activityDetail(for: error))
                }
            }
            self.syncingRecordIDs.remove(recordID)
            await self.reload()
        }
    }

    private func refreshWhileSyncing(recordID: UUID) async {
        while syncingRecordIDs.contains(recordID) && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await reloadKeepingEmbeddingCoverage(whileSyncing: recordID)
        }
    }

    private func syncBrowserProfile(_ record: ConnectorRecord) async {
        guard !syncingRecordIDs.contains(record.id) else { return }
        syncingRecordIDs.insert(record.id)
        let refreshTask = Task { [weak self] in
            await self?.refreshWhileSyncing(recordID: record.id)
        }
        defer {
            refreshTask.cancel()
            syncingRecordIDs.remove(record.id)
        }

        do {
            let refreshed = try await coordinator.sync(id: record.id)
            startBackgroundIndexing()
            let count = "\(refreshed.documentCount) \(refreshed.documentCount == 1 ? "item" : "items")"
            appendActivity(for: refreshed, state: .completed, detail: "Initial browser sync complete · \(count)")
        } catch {
            alertMessage = error.localizedDescription
            if let current = await self.record(id: record.id) {
                appendActivity(for: current, state: .needsAttention, detail: activityDetail(for: error))
            }
        }
    }

    private func syncBrowserProfiles(_ records: [ConnectorRecord]) async {
        await withTaskGroup(of: Void.self) { group in
            for record in records {
                group.addTask { [weak self, record] in
                    guard let self else { return }
                    await self.syncBrowserProfile(record)
                }
            }
            await group.waitForAll()
        }
    }

    private func refresh(_ candidates: [ConnectorRecord]) async {
        guard !candidates.isEmpty else { return }
        await refreshSchedulerInstance().runRefresh(candidates)
        startBackgroundIndexing()
        await reload()
    }

    private func startAutomaticRefreshAfterRecovery() async {
        automaticWorkHasStarted = true
        guard !isAutomaticWorkPaused else {
            await reload()
            return
        }
        // The refresh loop starts before recovery, not after it. Recovery can
        // run a first index of a large folder for many minutes, and the other
        // sources' refreshes must not wait for that. The loop's first tick is
        // one interval away, and the coordinator joins a sync that is already
        // running instead of starting a second one.
        if automaticSyncInterval != nil { await refreshSchedulerInstance().start() }
        // For the same reason recovery runs beside the rest of launch: the
        // sources it is not touching are resynced and embedded meanwhile.
        async let recovery: Void = recoverInterruptedSyncsShowingProgress()
        await reload()
        // After an update that changes how documents are split, resync first:
        // embedding chunks that are about to be replaced would be wasted.
        await refreshSourcesWithOutdatedChunks()
        if !Task.isCancelled {
            // Launch backfill: embed whatever earlier runs, or the resync above,
            // left without a current vector. It runs beside the refresh loop
            // instead of delaying it.
            startBackgroundIndexing()
            await retryAuthorizationNeededSources()
        }
        await recovery
        guard !Task.isCancelled else { return }
        await reload()
        // Whatever recovery committed has no vectors yet.
        startBackgroundIndexing()
    }

    private func recoverInterruptedSyncsShowingProgress() async {
        // No view action started recovery, so nothing else would reload the
        // list to show its progress.
        let progressReload = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await self?.reload()
            }
        }
        await coordinator.recoverInterruptedSyncs()
        progressReload.cancel()
    }

    /// After an update that changes how documents are split, resync the
    /// affected sources now instead of at their next scheduled refresh. Each
    /// one keeps answering from its previous verified index until its sync
    /// commits the re-chunked one.
    private func refreshSourcesWithOutdatedChunks() async {
        let outdatedSourceIDs = await repository.sourceIDsWithOutdatedChunks()
        guard !outdatedSourceIDs.isEmpty else { return }
        await refresh(records.filter {
            outdatedSourceIDs.contains($0.id)
                && ($0.status == .ready || $0.status == .failed)
                && !syncingRecordIDs.contains($0.id)
        })
    }

    /// When the first source reaches the chosen age.
    private var nextDueDate: Date? {
        guard let automaticSyncInterval else { return nil }
        return records.filter { $0.status == .ready }.compactMap(\.lastSuccessfulSync).min()?
            .addingTimeInterval(automaticSyncInterval.timeInterval)
    }

    private func refreshSchedulerInstance() -> ConnectorRefreshScheduler {
        if let refreshScheduler { return refreshScheduler }
        let coordinator = self.coordinator
        let scheduler = ConnectorRefreshScheduler(
            interval: Self.automaticRefreshInterval,
            dueAfter: automaticSyncInterval,
            maximumConcurrentRefreshes: 3,
            loadCandidates: { await coordinator.records() },
            refresh: { record in try await coordinator.sync(id: record.id) },
            onEvent: { [weak self] event in
                await self?.handleRefreshEvent(event)
            }
        )
        refreshScheduler = scheduler
        return scheduler
    }

    /// Internal rather than private so tests can drive the scheduler's event path.
    func handleRefreshEvent(_ event: ConnectorRefreshEvent) async {
        switch event {
        case .scheduled(let date):
            nextAutomaticRefresh = max(date, nextDueDate ?? date)
        case .started(let sourceID):
            guard let record = await record(id: sourceID) else { return }
            syncingRecordIDs.insert(sourceID)
            // Keeps the list's progress line current until this source's
            // `.succeeded` or `.failed` event removes it from `syncingRecordIDs`.
            Task { [weak self] in
                await self?.refreshWhileSyncing(recordID: sourceID)
            }
            appendActivity(for: record, state: .syncing, detail: "Background refresh started")
            if let index = records.firstIndex(where: { $0.id == sourceID }) {
                records[index].status = .syncing
                records[index].lastError = nil
            }
        case .succeeded(let sourceID, let documentCount):
            syncingRecordIDs.remove(sourceID)
            // Every committed refresh, including the scheduled ones, is
            // followed by an indexing pass: a re-sync that replaced chunks
            // dropped their vectors, and only the backfill restores them.
            startBackgroundIndexing()
            await reload()
            guard let record = records.first(where: { $0.id == sourceID }) else { return }
            let count = "\(documentCount) \(documentCount == 1 ? "item" : "items")"
            appendActivity(for: record, state: .completed, detail: "Background refresh complete · \(count)")
        case .failed(let sourceID, _):
            syncingRecordIDs.remove(sourceID)
            await reload()
            guard let record = records.first(where: { $0.id == sourceID }) else { return }
            let detail = record.status == .needsAuthorization
                ? "Authorization required"
                : "Refresh needs attention"
            appendActivity(for: record, state: .needsAttention, detail: detail)
        case .stillStoppingPreviousSync(let sourceID):
            syncingRecordIDs.remove(sourceID)
            await reload()
            guard let record = records.first(where: { $0.id == sourceID }) else { return }
            appendActivity(for: record, state: .syncing, detail: Self.previousSyncStillStoppingDetail)
        case .stopped:
            syncingRecordIDs.removeAll()
            nextAutomaticRefresh = nil
        }
    }

    /// Starts an indexing pass without holding up the caller or any sync
    /// state. There is one background task at most: a pass requested while it
    /// runs is noted and run by the same task, so a long drain never collects
    /// waiting tasks that would all reload when it ends.
    func startBackgroundIndexing() {
        // What is not indexed yet stays queued in the database; the pass that
        // follows a pause finds it.
        // Without the model a pass could only fail, and the next one would then
        // wait for minutes although the model arrives in between.
        guard !isAutomaticWorkPaused, !isEmbeddingModelMissing(),
              indexingProvider != nil, selectedEmbeddingModel != nil else { return }
        indexingPassIsRequested = true
        guard indexingTask == nil else { return }
        isBuildingSemanticIndex = true
        startEmbeddingProgressUpdates()
        indexingTask = Task { [weak self] in
            guard let self else { return }
            var retryAt: Date?
            while self.indexingPassIsRequested {
                self.indexingPassIsRequested = false
                retryAt = await self.processIndexingIfConfigured()
            }
            self.indexingTask = nil
            self.embeddingProgressTask?.cancel()
            self.embeddingProgressTask = nil
            self.isBuildingSemanticIndex = false
            self.scheduleIndexingRetry(at: retryAt)
            // The one index-wide coverage count of the pass.
            await self.reload()
        }
    }

    /// Shows embedding progress at a modest interval while a pass runs, from
    /// the job coordinator's counters. It runs no database query, so a chat
    /// question never waits behind it.
    private func startEmbeddingProgressUpdates() {
        guard embeddingProgressTask == nil else { return }
        let interval = embeddingProgressRefreshInterval
        embeddingProgressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                let embeddedChunkCounts = await self.coordinator.indexingEmbeddedChunkCounts()
                guard !Task.isCancelled else { return }
                self.showEmbeddingProgress(embeddedChunkCounts)
            }
        }
    }

    private func showEmbeddingProgress(_ embeddedChunkCounts: [UUID: Int]) {
        var health = indexHealthBySourceID
        for (sourceID, baseline) in embeddingCoverageBaseline {
            let embeddedSinceBaseline = (embeddedChunkCounts[sourceID] ?? 0)
                - (embeddedChunkCountsAtBaseline[sourceID] ?? 0)
            // Negative after the vectors of an earlier model version were
            // deleted.
            guard embeddedSinceBaseline != 0 else { continue }
            var coverage = baseline
            coverage.embeddedChunkCount = max(0, min(
                baseline.targetChunkCount,
                baseline.embeddedChunkCount + embeddedSinceBaseline
            ))
            health[sourceID]?.embeddingCoverage = coverage
        }
        if health != indexHealthBySourceID { indexHealthBySourceID = health }
    }

    /// Embedding work that failed waits out a cooldown in the job coordinator.
    /// Nothing else would start a pass when it ends (a sync that changes
    /// nothing emits no work), so the store schedules one.
    private func scheduleIndexingRetry(at retryAt: Date?) {
        indexingRetryTask?.cancel()
        indexingRetryTask = nil
        guard let retryAt, !indexingRetriesAreStopped else { return }
        // One second past the cooldown, so the pass finds it over.
        let delay = Duration.seconds(max(0, retryAt.timeIntervalSinceNow) + 1)
        let sleep = indexingRetrySleep
        indexingRetryTask = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.indexingRetryTask = nil
            self.startBackgroundIndexing()
        }
    }

    private func stopIndexingRetries() {
        indexingRetriesAreStopped = true
        indexingRetryTask?.cancel()
        indexingRetryTask = nil
    }

    @discardableResult
    private func processIndexingIfConfigured() async -> Date? {
        guard let indexingProvider, let selectedEmbeddingModel else { return nil }
        return await coordinator.processQueuedIndexing(
            using: indexingProvider,
            embeddingModel: selectedEmbeddingModel()
        )
    }

    private func record(id: UUID) async -> ConnectorRecord? {
        await coordinator.records().first { $0.id == id }
    }

    private func activityDetail(for error: Error) -> String {
        guard let error = error as? ConnectorError else {
            return "Refresh needs attention"
        }

        if case .permissionDenied = error {
            return "Authorization required"
        }
        return "Refresh needs attention"
    }

    static let previousSyncStillStoppingDetail = "Still finishing the previous sync · will try again"

    private func appendActivity(
        for record: ConnectorRecord,
        state: SourceSyncActivityState,
        detail: String
    ) {
        syncActivity.insert(
            SourceSyncActivity(
                sourceID: record.id,
                sourceName: record.displayName,
                state: state,
                detail: detail
            ),
            at: 0
        )
        if syncActivity.count > 12 {
            syncActivity.removeLast(syncActivity.count - 12)
        }
    }
}
