import Combine
import Foundation

/// Whether questions can be answered, and what they wait for. An answer given
/// while the first sources are only half read would say that something is not
/// there although it is.
@MainActor
final class ReadinessStore: ObservableObject {
    enum Lock: Equatable {
        /// The two models are not here.
        case models
        /// The first sources are read and indexed; how far, once that is known.
        case learning(Double?)
    }

    @Published private(set) var lock: Lock? = .models
    /// How long the learning still takes, once its speed is known.
    @Published private(set) var minutesLeft: Int?

    private let inferenceStore: InferenceStore
    private let sourceLibrary: SourceLibraryStore
    private let onboardingStore: OnboardingStore
    private let defaults: UserDefaults
    private var updates: AnyCancellable?
    private var start: (date: Date, fraction: Double)?
    private static let key = "MacBrain.Readiness.hasLearnedFirstSources"

    init(
        inferenceStore: InferenceStore, sourceLibrary: SourceLibraryStore, onboardingStore: OnboardingStore,
        defaults: UserDefaults = .standard
    ) {
        self.inferenceStore = inferenceStore
        self.sourceLibrary = sourceLibrary
        self.onboardingStore = onboardingStore
        self.defaults = defaults
        // They announce a change before they make it, so it is read afterwards.
        updates = Publishers.Merge3(
            inferenceStore.objectWillChange, sourceLibrary.objectWillChange, onboardingStore.objectWillChange
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in
            MainActor.assumeIsolated { self?.update() }
        }
        update()
    }

    var canAnswer: Bool { lock == nil }

    /// Also called before a question is sent, so that no change is missed.
    func update(now: Date = .now) {
        let new = currentLock()
        if new != lock { lock = new }
        estimate(now: now)
    }

    private func currentLock() -> Lock? {
        guard inferenceStore.isBrainReady else { return .models }
        // Once only: a source added later says so in the strip above the chat,
        // and does not take the chat away from what was learned before.
        guard !defaults.bool(forKey: Self.key) else { return nil }
        let records = sourceLibrary.records
        let health = sourceLibrary.indexHealthBySourceID
        if BackgroundActivity.sources(records: records, healthBySourceID: health) != nil { return .learning(nil) }
        // Counted also between a sync and the indexing pass that follows it.
        if let index = BackgroundActivity.index(isBuilding: true, healthBySourceID: health) {
            return .learning(index.fraction)
        }
        // Just synced, and not counted yet.
        if records.contains(where: {
            guard let health = health[$0.id], health.isSearchable else { return false }
            return health.chunkCount > 0 && health.embeddingCoverage == nil
        }) { return .learning(nil) }
        let hasLearned = OnboardingPresentation.readySummary(records: records, healthBySourceID: health).hasSearchableSource
        // During setup more sources may follow the first.
        if hasLearned, !onboardingStore.isPresented { defaults.set(true, forKey: Self.key) }
        return nil
    }

    private func estimate(now: Date) {
        guard case .learning(let fraction?) = lock else {
            start = nil
            if minutesLeft != nil { minutesLeft = nil }
            return
        }
        guard let start, fraction >= start.fraction else {
            start = (now, fraction)
            return
        }
        let elapsed = now.timeIntervalSince(start.date), gained = fraction - start.fraction
        guard elapsed >= 15, gained >= 0.005 else { return }
        let minutes = max(1, Int((elapsed * (1 - fraction) / gained / 60).rounded(.up)))
        if minutes != minutesLeft { minutesLeft = minutes }
    }
}
