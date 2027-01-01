import Foundation
import Testing
@testable import MacBrain

struct OnboardingPresentationTests {
    @Test
    func readySummaryUsesOnlyVerifiedConnectorHealthForExamples() {
        let notes = record(kind: .appleNotes, status: .ready)
        let calendar = record(kind: .calendar, status: .ready)
        let mail = record(kind: .appleMail, status: .ready)
        let health: [UUID: ConnectorIndexHealth] = [
            notes.id: verifiedHealth(for: notes, count: 3),
            calendar.id: verifiedHealth(for: calendar, count: 0),
        ]

        let summary = OnboardingPresentation.readySummary(
            records: [notes, calendar, mail],
            healthBySourceID: health
        )

        #expect(summary.hasSearchableSource)
        #expect(summary.exampleQuestions == [
            "Which notes did I edit this week?", "What’s on my calendar this week?",
            "How many notes do I have?", "What’s on my calendar today?",
        ])
    }

    @Test
    func thereAreNoQuestionsWithoutASourceThatCanBeSearched() {
        #expect(OnboardingPresentation.readySummary(records: [], healthBySourceID: [:]).exampleQuestions.isEmpty)
        let summary = OnboardingPresentation.readySummary(
            records: [record(kind: .messages, status: .needsAuthorization), record(kind: .photos, status: .failed)],
            healthBySourceID: [:]
        )
        #expect(!summary.hasSearchableSource)
        #expect(summary.exampleQuestions.isEmpty)
    }

    @Test(arguments: SourceConnectorKind.allCases)
    func everySourceSaysHowItsAccessIsAllowed(kind: SourceConnectorKind) {
        let guide = AccessSteps(kind: kind, appName: "MacBrain")
        #expect(guide.steps.count >= 2)
        #expect(guide.steps.contains { $0.contains("MacBrain") })
        #expect(guide.mayNeedRelaunch == guide.steps.contains { $0.contains("Full Disk Access") })
        #expect(kind.privacySettingsURL != nil)
    }

    @Test
    func everySourceGetsAQuestionBeforeOneGetsTwo() {
        let records = [SourceConnectorKind.appleNotes, .appleMail, .calendar, .messages, .photos].map { record(kind: $0, status: .ready) }
        let health = Dictionary(uniqueKeysWithValues: records.map { ($0.id, verifiedHealth(for: $0, count: 1)) })
        #expect(OnboardingPresentation.readySummary(records: records, healthBySourceID: health).exampleQuestions == [
            "Which notes did I edit this week?", "How many emails did I get today?",
            "What’s on my calendar this week?", "How many messages did I get this week?",
        ])
    }

    /// Setup and Sources wait like this while System Settings is open.
    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func aSourceConnectsByItselfOnceItsAccessIsAllowed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbrain-access-\(UUID().uuidString)")
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"))
        let access = SwitchedAccess()
        let connector = RefusedConnector(access: access)
        let store = SourceLibraryStore(
            repository: repository, coordinator: LocalSourceCoordinator(repository: repository, connectors: [connector]),
            accessChecker: access
        )
        store.addAndSync(kind: .messages, displayName: "Messages", configuration: .init())
        while store.records.first?.status != .needsAuthorization { try await Task.sleep(for: .milliseconds(10)) }

        let watch = Task { await store.watchForAllowedAccess(every: .milliseconds(20)) }
        defer { watch.cancel() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await connector.syncCount == 1, "A refused source is not tried again and again.")

        access.allow()
        while store.records.first?.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await connector.syncCount == 2)
    }

    @MainActor
    @Test
    func setupNeedsMacBrainsOwnModelsAlsoBesideAnotherOne() async throws {
        let provider = ModelDownloadProvider(installed: ["llama3.2:3b"])
        let store = InferenceStore(provider: provider, preferences: UserDefaults(suiteName: UUID().uuidString)!)
        await store.refresh()
        #expect(store.selectedChatModel == "llama3.2:3b")
        #expect(store.missingRequiredModels.count == 2)

        store.downloadRequiredModels()
        #expect(store.setupProgress == 0)
        #expect(BackgroundActivity.brain(store)?.retryTitle == nil)
        for _ in 0..<200 where store.setupProgress != nil { try await Task.sleep(for: .milliseconds(10)) }

        #expect(BackgroundActivity.brain(store) == nil)
        #expect(store.missingRequiredModels.isEmpty)
        #expect(store.selectedChatModel == LocalModelProfile.balancedChat.rawValue)
        #expect(store.selectedEmbeddingModel == LocalModelProfile.lightweightEmbedding.rawValue)
        #expect(store.isReadyForLocalChat)
    }

    @Test
    func onlyAFirstSyncIsAnnounced() {
        let notes = record(kind: .appleNotes, status: .ready)
        let mail = record(kind: .appleMail, status: .syncing)
        let messages = record(kind: .messages, status: .syncing)
        #expect(BackgroundActivity.sources(
            records: [notes], healthBySourceID: [notes.id: verifiedHealth(for: notes, count: 3)]
        ) == nil)
        // Synced before, and now once more.
        #expect(BackgroundActivity.sources(
            records: [mail], healthBySourceID: [mail.id: verifiedHealth(for: mail, count: 3)]
        ) == nil)
        #expect(BackgroundActivity.sources(records: [mail, messages], healthBySourceID: [:])?.title
            == "Connecting Mail and Messages")
        let many = [SourceConnectorKind.appleNotes, .appleMail, .calendar, .reminders].map { record(kind: $0, status: .syncing) }
        #expect(BackgroundActivity.sources(records: many, healthBySourceID: [:])?.title
            == "Connecting Notes, Mail and 2 more")
    }

    @Test
    func indexingIsAnnouncedWhileMuchIsLeft() {
        let mail = record(kind: .appleMail, status: .ready)
        var health = verifiedHealth(for: mail, count: 1_000)
        health.embeddingCoverage = EmbeddingCoverage(embeddedChunkCount: 250, liveChunkCount: 1_000)
        #expect(BackgroundActivity.index(isBuilding: true, healthBySourceID: [mail.id: health])?.fraction == 0.25)
        #expect(BackgroundActivity.index(isBuilding: false, healthBySourceID: [mail.id: health]) == nil)
        health.embeddingCoverage?.embeddedChunkCount = 990
        #expect(BackgroundActivity.index(isBuilding: true, healthBySourceID: [mail.id: health]) == nil)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func aDownloadCutOffByARestartGoesOnByItself() async throws {
        let preferences = UserDefaults(suiteName: UUID().uuidString)!
        let first = InferenceStore(provider: ModelDownloadProvider(installed: [], hangs: true), preferences: preferences)
        await first.refresh()
        #expect(first.setupProgress == nil, "Nothing is downloaded before it was asked for.")
        first.downloadRequiredModels()

        let relaunched = InferenceStore(provider: ModelDownloadProvider(installed: []), preferences: preferences)
        await relaunched.refresh()
        #expect(relaunched.setupProgress != nil)
        while !relaunched.isBrainReady || relaunched.setupProgress != nil { try await Task.sleep(for: .milliseconds(10)) }

        // Cancelled, it stays cancelled.
        first.cancelDownload()
        let afterCancel = InferenceStore(provider: ModelDownloadProvider(installed: []), preferences: preferences)
        await afterCancel.refresh()
        #expect(afterCancel.setupProgress == nil)
    }

    @MainActor
    @Test
    func aFailedDownloadCanBeTriedAgain() async throws {
        let store = InferenceStore(
            provider: ModelDownloadProvider(installed: [], fails: true),
            preferences: UserDefaults(suiteName: UUID().uuidString)!
        )
        await store.refresh()
        for _ in 0..<2 {
            store.downloadRequiredModels()
            #expect(store.setupProgress == 0)
            #expect(store.lastError == nil)
            for _ in 0..<200 where store.setupProgress != nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(store.lastError != nil)
            #expect(BackgroundActivity.brain(store)?.retryTitle == "Try now")
        }
    }

    private func record(
        kind: SourceConnectorKind,
        status: ConnectorStatus
    ) -> ConnectorRecord {
        ConnectorRecord(
            kind: kind,
            displayName: kind.displayName,
            configuration: .init(initialSyncCompleted: status == .ready),
            status: status,
            lastSuccessfulSync: status == .ready ? .now : nil
        )
    }

    private func verifiedHealth(
        for record: ConnectorRecord,
        count: Int
    ) -> ConnectorIndexHealth {
        ConnectorIndexHealth(
            sourceID: record.id,
            documentCount: count,
            chunkCount: count,
            contentRevision: "revision-\(count)",
            initialSyncCompleted: true,
            lastSuccessfulSync: .now,
            lastVerifiedAt: .now
        )
    }
}

/// Ollama with some models, to which others can be downloaded.
private actor ModelDownloadProvider: InferenceProvider {
    private var installed: [String]
    private let fails: Bool
    private var failures: Int
    private let hangs: Bool

    init(installed: [String], fails: Bool = false, hangs: Bool = false, failures: Int = 0) {
        self.failures = failures
        self.hangs = hangs
        self.installed = installed
        self.fails = fails
    }

    func status() async -> InferenceProviderStatus {
        .ready(models: installed.map { InferenceModel(name: $0, size: nil, parameterSize: nil, quantization: nil) })
    }

    private func failsNow() -> Bool {
        if fails { return true }
        guard failures > 0 else { return false }
        failures -= 1
        return true
    }

    private func install(_ model: String) { installed.append(model) }

    nonisolated func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] { [] }

    nonisolated func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { continuation in
            Task {
                if self.hangs { return }
                guard await !self.failsNow() else { return continuation.finish(throwing: URLError(.notConnectedToInternet)) }
                continuation.yield(OllamaPullProgress(status: "pulling", completed: 1_000_000_000, total: 2_000_000_000))
                await self.install(model)
                continuation.finish()
            }
        }
    }
}

private final class SwitchedAccess: SourceAccessChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var isAllowed = false

    func allow() { lock.withLock { isAllowed = true } }
    var allowed: Bool { lock.withLock { isAllowed } }
    func isAccessRefused(for record: ConnectorRecord) -> Bool { !allowed }
}

private actor RefusedConnector: SourceConnector {
    nonisolated let kind: SourceConnectorKind = .messages
    private let access: SwitchedAccess
    private(set) var syncCount = 0

    init(access: SwitchedAccess) { self.access = access }

    func sync(record: ConnectorRecord) async throws -> [ConnectorDocument] {
        syncCount += 1
        guard access.allowed else { throw ConnectorError.permissionDenied("Full Disk Access is needed.") }
        return [ConnectorDocument(connectorID: record.id, externalID: "1", title: "Hello", text: "Hello", sourceLabel: "Messages")]
    }
}

@MainActor
struct KeepingAwakeTests {
    @Test
    func theMacStaysAwakeUntilTheBrainIsReady() {
        var begun = 0, ended = 0
        let keeper = WakeKeeper(begin: { _ in begun += 1; return NSObject() }, end: { _ in ended += 1 })
        keeper.update(nil)
        #expect(!keeper.isKeepingAwake)
        keeper.update(.downloading(0.5))
        keeper.update(.downloading(0.9))
        keeper.update(.reading(nil))
        keeper.update(.reading(0.3))
        #expect(keeper.isKeepingAwake)
        #expect(begun == 1, "One activity for both steps.")
        keeper.update(nil)
        #expect(!keeper.isKeepingAwake)
        #expect(ended == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func workThatIsStuckDoesNotKeepTheMacAwakeForEver() async throws {
        let keeper = WakeKeeper(patience: .milliseconds(50), begin: { _ in NSObject() }, end: { _ in })
        keeper.update(.reading(0.3))
        #expect(keeper.isKeepingAwake)
        while keeper.isKeepingAwake { try await Task.sleep(for: .milliseconds(10)) }
        keeper.update(.reading(0.4))
        #expect(keeper.isKeepingAwake, "It goes on, so the Mac stays awake again.")
        keeper.update(nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aBrokenOffDownloadIsTriedAgainByItself() async throws {
        let provider = ModelDownloadProvider(installed: [], failures: 2)
        let store = InferenceStore(provider: provider, preferences: UserDefaults(suiteName: UUID().uuidString)!)
        store.downloadRetryDelay = .milliseconds(20)
        await store.refresh()
        store.downloadRequiredModels()
        while !store.isBrainReady { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!store.setupDownloadFailed)
    }
}

struct AutomationPermissionTests {
    @Test
    func notesIsNotReadWhenTheUserRefuses() async {
        let connector = AppleNotesConnector(scriptExecutor: AppleScriptExecutor(
            runScript: { _ in Issue.record("Asked first, and refused."); return "" },
            automationStatus: { _ in OSStatus(errAEEventNotPermitted) }
        ))
        await #expect(throws: ConnectorError.self) {
            _ = try await connector.sync(record: ConnectorRecord(
                kind: .appleNotes, displayName: "Notes", configuration: .init(), status: .ready
            ))
        }
    }
}
