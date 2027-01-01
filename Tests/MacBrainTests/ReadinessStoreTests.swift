import Foundation
import Testing
@testable import MacBrain

@MainActor
struct ReadinessStoreTests {
    @Test(.timeLimit(.minutes(1)))
    func questionsWaitForTheModelsAndForTheFirstSourcesToBeLearned() async throws {
        let setup = try await Setup()
        #expect(setup.readiness.lock == .models)

        await setup.provider.install()
        await setup.inference.refresh()
        setup.readiness.update()
        #expect(setup.readiness.canAnswer, "Without a source there is nothing to wait for.")

        let source = try await setup.addSource(embedded: 0, of: 1_000)
        setup.readiness.update()
        #expect(setup.readiness.lock == .learning(0))
        try await setup.embed(source, count: 560)
        setup.readiness.update()
        #expect(setup.readiness.lock == .learning(0.56))
        #expect(!setup.readiness.canAnswer)

        try await setup.embed(source, count: 1_000)
        setup.readiness.update()
        #expect(setup.readiness.canAnswer)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSourceAddedLaterDoesNotLockTheChatAgain() async throws {
        let setup = try await Setup()
        await setup.provider.install()
        await setup.inference.refresh()
        let first = try await setup.addSource(embedded: 1_000, of: 1_000)
        setup.readiness.update()
        #expect(setup.readiness.canAnswer)

        // Setup is still open: what follows belongs to the first sources.
        try await setup.embed(first, count: 100)
        setup.readiness.update()
        #expect(!setup.readiness.canAnswer)

        try await setup.embed(first, count: 1_000)
        setup.onboarding.complete(mode: .configured)
        setup.readiness.update()
        #expect(setup.readiness.canAnswer)
        try await setup.embed(first, count: 100)
        setup.readiness.update()
        #expect(setup.readiness.canAnswer)
    }

    @Test(.timeLimit(.minutes(1)))
    func theTimeLeftFollowsTheSpeed() async throws {
        let setup = try await Setup()
        await setup.provider.install()
        await setup.inference.refresh()
        let source = try await setup.addSource(embedded: 100, of: 1_000)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        setup.readiness.update(now: start)
        #expect(setup.readiness.minutesLeft == nil)
        try await setup.embed(source, count: 200)
        setup.readiness.update(now: start.addingTimeInterval(60))
        #expect(setup.readiness.minutesLeft == 8)
    }
}

/// The stores over made-up sources, whose counts the test sets.
@MainActor
private struct Setup {
    let provider = Provider()
    let inference: InferenceStore
    let library: SourceLibraryStore
    let onboarding: OnboardingStore
    let readiness: ReadinessStore

    init() async throws {
        let defaults = UserDefaults(suiteName: "macbrain-readiness-\(UUID().uuidString)")!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-readiness-\(UUID().uuidString)")
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"))
        inference = InferenceStore(provider: provider, preferences: defaults)
        library = SourceLibraryStore(
            repository: repository, coordinator: LocalSourceCoordinator(repository: repository, connectors: [])
        )
        onboarding = OnboardingStore(defaults: defaults)
        readiness = ReadinessStore(
            inferenceStore: inference, sourceLibrary: library, onboardingStore: onboarding, defaults: defaults
        )
        await inference.refresh()
        readiness.update()
    }

    func addSource(embedded: Int, of total: Int) async throws -> UUID {
        let record = ConnectorRecord(
            kind: .appleNotes, displayName: "Notes", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: .now
        )
        library.show([record], health: [record.id: health(record.id, embedded: embedded, total: total)])
        return record.id
    }

    func embed(_ source: UUID, count: Int) async throws {
        library.show(library.records, health: [source: health(source, embedded: count, total: 1_000)])
    }

    private func health(_ id: UUID, embedded: Int, total: Int) -> ConnectorIndexHealth {
        var health = ConnectorIndexHealth(
            sourceID: id, documentCount: total, chunkCount: total, contentRevision: "1", initialSyncCompleted: true,
            lastSuccessfulSync: .now, lastVerifiedAt: .now
        )
        health.embeddingCoverage = EmbeddingCoverage(embeddedChunkCount: embedded, liveChunkCount: total)
        return health
    }
}

private actor Provider: InferenceProvider {
    private var isInstalled = false
    func install() { isInstalled = true }

    func status() async -> InferenceProviderStatus {
        .ready(models: isInstalled ? LocalModelProfile.allCases.map {
            InferenceModel(name: $0.rawValue, size: nil, parameterSize: nil, quantization: nil)
        } : [])
    }

    nonisolated func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { [] }
    nonisolated func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }
}
