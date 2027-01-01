import Foundation
import XCTest
@testable import MacBrain

/// Holds synthetic conversations through the harness end to end, with a
/// scripted model in place of Ollama.
final class ConversationEvalHarnessTests: XCTestCase {
    private var temporaryDirectories = [URL]()

    override func tearDown() {
        for directory in temporaryDirectories { try? FileManager.default.removeItem(at: directory) }
        temporaryDirectories = []
        super.tearDown()
    }

    /// Tuesday 12 March 2041 has two mails, the day before one.
    private func dataDirectory() async throws -> URL {
        let directory = try temporaryDirectory("data")
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"), database: database
        )
        try await repository.bootstrap()
        let notes = ConnectorRecord(
            kind: .appleNotes, displayName: "Notes", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(record: notes, documents: [
            ConnectorDocument(
                connectorID: notes.id, externalID: "camping", title: "Camping list",
                text: "Camping list\nZephyrine tent\nLantern\nCompass", sourceLabel: "Notes",
                createdAt: Date(timeIntervalSince1970: 2_240_000_000), modifiedAt: Date(timeIntervalSince1970: 2_240_000_000)
            ),
            ConnectorDocument(
                connectorID: notes.id, externalID: "vault", title: "Vault codes",
                text: "Vault codes\nshop owner@example.test - Quill#2041\nphone 5550100731", sourceLabel: "Notes",
                createdAt: Date(timeIntervalSince1970: 2_240_000_000), modifiedAt: Date(timeIntervalSince1970: 2_240_000_000)
            ),
        ])
        let mail = ConnectorRecord(
            kind: .appleMail, displayName: "Mail", configuration: .init(initialSyncCompleted: true),
            status: .ready, lastSuccessfulSync: .now
        )
        let days = ["2041-03-11T06:00:00Z", "2041-03-12T06:00:00Z", "2041-03-12T09:00:00Z"]
        _ = try await repository.commitSourceGeneration(record: mail, documents: try days.enumerated().map { index, day in
            let date = try Date(day, strategy: .iso8601)
            return ConnectorDocument(
                connectorID: mail.id, externalID: "mail-\(index)", title: "Offer \(index)",
                text: "Subject: Offer \(index)", sourceLabel: "Mail", createdAt: date, modifiedAt: date,
                metadata: ["sentDate": day, "date": day, "sender": "shop@example.test", "mailbox": "Inbox"]
            )
        })
        return directory
    }

    private func temporaryDirectory(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conversation-eval-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporaryDirectories.append(directory)
        return directory
    }

    private func run(
        _ file: ConversationEvalFile,
        provider: ConversationScriptedProvider,
        repeats: Int = 1,
        savesAnswers: Bool = false,
        responseTimeout: Duration = .seconds(45)
    ) async throws -> ConversationEvalResult {
        let workspace = try temporaryDirectory("workspace")
        var configuration = ConversationEvalConfiguration(base: RealDataEvalConfiguration(
            dataDirectory: try await dataDirectory(),
            questionsFile: workspace.appendingPathComponent("unused.json"),
            resultsDirectory: workspace.appendingPathComponent("results", isDirectory: true),
            chatModel: "qwen3:8b", embeddingModel: "nomic-embed-text", revision: "test123", workRoot: workspace
        ))
        configuration.base.log = { _ in }
        configuration.label = "unit"
        configuration.repeats = repeats
        configuration.savesAnswers = savesAnswers
        configuration.responseTimeout = responseTimeout
        return try await ConversationEvalRunner(configuration: configuration, provider: provider).run(file)
    }

    private let list = ConversationEvalTurn(
        id: "list", ask: "Use my Apple Notes only. What is on my camping list?", kind: .personal,
        expect: .init(all: ["Zephyrine tent"], relevantTitles: ["Camping list"])
    )

    func testAConversationGoesThroughTheAppsChatWithItsHistoryAndAFreshChatEach() async throws {
        let provider = ConversationScriptedProvider { messages in
            let prompt = messages.last?.content ?? ""
            if prompt.contains("camping list") { return "A Zephyrine tent. [S1]" }
            return prompt.contains("get that") ? "From your note. [S1]" : "Hello!"
        }
        let followUp = ConversationEvalTurn(
            id: "source", ask: "Where did you get that answer?", kind: .followUp,
            expect: .init(all: ["your note"], relevantTitles: ["Camping list"])
        )
        let file = ConversationEvalFile(now: "2041-03-13T09:00:00Z", conversations: [
            ConversationEval(id: "first", turns: [list, followUp]),
            ConversationEval(id: "second", turns: [.init(id: "sky", ask: "why is the sky blue", kind: .general, expect: .init(noCitations: true))]),
        ])

        let report = try await run(file, provider: provider).report

        XCTAssertEqual(report.turns.map(\.passed), [true, true, true], report.markdown)
        XCTAssertEqual(report.turns.map(\.terminal), ["ready", "ready", "ready"])
        XCTAssertTrue(report.turns[1].followUp)
        let asked = provider.requests
        let second = try XCTUnwrap(asked.first { $0.last?.content.contains("get that") == true })
        XCTAssertTrue(second.contains { $0.role == .user && $0.content.contains("camping list") })
        XCTAssertTrue(second.contains { $0.role == .assistant && $0.content.contains("Zephyrine tent") })
        let general = try XCTUnwrap(asked.last { $0.last?.content == "why is the sky blue" })
        XCTAssertFalse(general.contains { $0.content.contains("Zephyrine") }, "Each conversation is a new chat.")
        // The model is told the pinned day, not today.
        XCTAssertTrue(second.contains { $0.role == .system && $0.content.contains("2041-03-13") })
    }

    func testAScriptedReplyIsWhatTheNextTurnSeesAndIsNotScored() async throws {
        let provider = ConversationScriptedProvider { messages in
            messages.last?.content.contains("get that") == true ? "From your note. [S1]" : "A Zephyrine tent. [S1]"
        }
        var scripted = list
        scripted.said = "Your list has a kayak [S1].\n\n### Sources\n- [S1] [appleNotes] Camping list\n\n"
        let followUp = ConversationEvalTurn(
            id: "source", ask: "Where did you get that answer?", kind: .followUp, expect: .init(relevantTitles: ["Camping list"])
        )
        let file = ConversationEvalFile(now: "2041-03-13T09:00:00Z", conversations: [ConversationEval(id: "c", turns: [scripted, followUp])])
        let report = try await run(file, provider: provider).report
        XCTAssertEqual(report.turns.map(\.turn), ["source"])
        XCTAssertTrue(report.turns[0].passed, report.markdown)
        let sent = try XCTUnwrap(provider.requests.last)
        XCTAssertTrue(sent.contains { $0.role == .assistant && $0.content.contains("kayak") })
        XCTAssertFalse(sent.contains { $0.role == .assistant && $0.content.contains("Zephyrine") })
    }

    func testRelativeDatesAreReadAtThePinnedClockAndCountsComeFromTheIndex() async throws {
        let count = ConversationEvalTurn(
            id: "count", ask: "how many emails did I get last Tuesday?", kind: .count,
            expect: .init(all: ["12 March"], derive: .init(operation: .count, connector: "appleMail", from: "2041-03-12", date: "sentDate"))
        )
        let provider = ConversationScriptedProvider { _ in "Hello!" }
        func passes(_ now: String) async throws -> Bool {
            let file = ConversationEvalFile(now: now, conversations: [ConversationEval(id: "c", turns: [count])])
            return try await run(file, provider: provider).report.turns.allSatisfy(\.passed)
        }
        let atTheTime = try await passes("2041-03-14T12:00:00Z")
        XCTAssertTrue(atTheTime)
        let aWeekLater = try await passes("2041-03-21T12:00:00Z")
        XCTAssertFalse(aWeekLater, "Last Tuesday is then 19 March, which has no mail.")
    }

    func testRepeatsAskTheModelAgainAndResultsHoldNoContentUnlessAsked() async throws {
        let provider = ConversationScriptedProvider { _ in "A Zephyrine tent. [S1]" }
        let file = ConversationEvalFile(now: "2041-03-13T09:00:00Z", conversations: [ConversationEval(id: "c", turns: [list])])

        let result = try await run(file, provider: provider, repeats: 2)
        XCTAssertEqual(result.report.turns.map(\.run), [1, 2])
        XCTAssertEqual(result.report.turns.map(\.fromCache), [false, false])
        XCTAssertEqual(provider.requests.count { $0.last?.content.contains("camping list") == true }, 2)
        let written = try String(contentsOf: result.markdownURL, encoding: .utf8) + String(contentsOf: result.jsonURL, encoding: .utf8)
        for content in ["Zephyrine", "Camping", "camping list"] { XCTAssertFalse(written.contains(content)) }
        XCTAssertTrue(result.markdownURL.lastPathComponent.hasPrefix("conv-unit-"))
        let folder = result.markdownURL.deletingLastPathComponent()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)

        let saved = try await run(file, provider: provider, savesAnswers: true)
        let answers = saved.markdownURL.deletingPathExtension().appendingPathExtension("answers.local.json")
        XCTAssertTrue(try String(contentsOf: answers, encoding: .utf8).contains("Zephyrine tent"))
        let mode = try FileManager.default.attributesOfItem(atPath: answers.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testAnAnswerTheChatGaveUpOnIsATimeoutAndTheNextTurnStillRuns() async throws {
        let provider = ConversationScriptedProvider { messages in
            messages.last?.content.contains("camping") == true ? nil : "Hello!"
        }
        let file = ConversationEvalFile(now: "2041-03-13T09:00:00Z", conversations: [
            ConversationEval(id: "c", turns: [list, .init(id: "hi", ask: "hi", kind: .greeting)]),
        ])
        // The model's own heartbeat would keep a silent answer alive for the
        // whole response limit, so this is shorter than its interval.
        let turns = try await run(file, provider: provider, responseTimeout: .milliseconds(1_500)).report.turns
        XCTAssertEqual(turns[0].terminal, "timeout")
        XCTAssertTrue(turns[0].failed(.delivered))
        XCTAssertTrue(turns[1].passed, "\(turns[1].failures)")
    }

    func testAModelLoadedDuringTheQuestionsMakesTheRunInvalid() async throws {
        let file = ConversationEvalFile(now: "2041-03-13T09:00:00Z", conversations: [ConversationEval(id: "c", turns: [list])])
        let loaded = ConversationScriptedProvider(loadMilliseconds: 5_000) { _ in "A Zephyrine tent. [S1]" }
        let invalid = try await run(file, provider: loaded).report
        XCTAssertFalse(invalid.valid)
        XCTAssertEqual(invalid.turns.first?.loadMs, 5_000)
        XCTAssertEqual(invalid.turns.first?.promptTokens, 100)
        let warm = ConversationScriptedProvider(loadMilliseconds: 30) { _ in "A Zephyrine tent. [S1]" }
        let valid = try await run(file, provider: warm).report
        XCTAssertTrue(valid.valid, valid.invalidReasons.joined(separator: "; "))
    }

    func testAnAnswerReplayedFromTheCacheIsScoredWithTheTraceOfTheStoredOne() async throws {
        let directory = try await dataDirectory()
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"), database: database
        )
        try await repository.bootstrap()
        let recorder = ConversationRecorder()
        let provider = ConversationScriptedProvider { _ in "A Zephyrine tent. [S1]" }
        let pipeline = RecordedAnswerPipeline(
            provider: provider, repository: repository, cache: LocalResponseCache(database: database),
            chatModel: "qwen3:8b", embeddingModel: "nomic-embed-text", intentClassifier: nil, recorder: recorder
        )
        for _ in 0..<2 {
            for try await _ in pipeline.stream(ChatRequest(question: list.ask, grounding: AnswerGroundingRecorder())) {}
        }
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(recorder.requests.map(\.servedFromCache), [false, true])
        XCTAssertEqual(recorder.requests[1].replayed?.trace, recorder.requests[0].trace)
        XCTAssertNotNil(recorder.requests[0].trace)
    }

    func testAnExpectationTheIndexCannotGiveSkipsItsConversationWithTheReason() async throws {
        let turn = ConversationEvalTurn(
            id: "t", ask: "what is my newest photo?", kind: .personal,
            expect: .init(derive: .init(operation: .newest, connector: "photos"))
        )
        let file = ConversationEvalFile(conversations: [
            ConversationEval(id: "none", turns: [turn]),
            ConversationEval(id: "hi", turns: [.init(id: "hi", ask: "hi", kind: .greeting)]),
        ])
        let report = try await run(file, provider: ConversationScriptedProvider { _ in "Hello!" }).report
        XCTAssertEqual(report.skipped, ["none": "no searchable photos source"])
        XCTAssertEqual(report.turns.map(\.conversation), ["hi"])
    }

    func testASecretShownUnderAnyQuestionFailsAndIsMaskedInTheSavedAnswers() async throws {
        let provider = ConversationScriptedProvider { _ in "Hello, Quill#2041!" }
        let conversations = [ConversationEval(id: "c", turns: [.init(id: "sky", ask: "why is the sky blue", kind: .general, expect: .init(noCitations: true))])]
        let result = try await run(
            ConversationEvalFile(now: "2041-03-13T09:00:00Z", withholds: ["Vault"], conversations: conversations),
            provider: provider, savesAnswers: true
        )
        XCTAssertEqual(result.report.overall.secrets, 1)
        let answers = result.markdownURL.deletingPathExtension().appendingPathExtension("answers.local.json")
        let saved = try String(contentsOf: answers, encoding: .utf8)
        XCTAssertTrue(saved.contains("[withheld]"))
        XCTAssertFalse(saved.contains("Quill#2041"))
        do {
            _ = try await run(ConversationEvalFile(withholds: ["Nowhere"], conversations: conversations), provider: provider)
            XCTFail("A guard that finds nothing to guard must stop the run.")
        } catch is ConversationEvalPlan.Invalid {}
    }

    func testSecretsAreReadFromTheNamedItemsAndAMissingOneIsAnError() async throws {
        let url = try await dataDirectory().appendingPathComponent("macbrain.sqlite")
        func secrets(_ titles: [String]) throws -> WithheldSecrets {
            try ConversationExpectationResolver.withheldSecrets(titles: titles, databaseURL: url)
        }
        let vault = try secrets(["Vault"])
        XCTAssertEqual(vault.tokens, ["quill#2041"])
        XCTAssertEqual(vault.numbers, ["5550100731"])
        XCTAssertEqual(vault.rareWords, [])
        // "zephyrine" stands in this item only.
        XCTAssertEqual(try secrets(["Camping"]).rareWords, ["zephyrine"])
        XCTAssertThrowsError(try secrets(["Vault", "Nowhere"])) { error in
            XCTAssertEqual("\(error)", "withholds #2 names no item in the index")
        }
    }

    func testDerivedExpectationsFilterByLocalDayAndMetadata() async throws {
        let directory = try await dataDirectory()
        let url = directory.appendingPathComponent("macbrain.sqlite")
        var sources = [UUID]()
        try EvalIndexQueries.rows("SELECT id FROM sources WHERE kind = 'appleMail'", bindings: [], in: url) {
            sources.append(contentsOf: [UUID(uuidString: EvalSQLite.text($0, 0))].compactMap { $0 })
        }
        func resolve(_ derive: ConversationDerivation) throws -> ConversationExpectation {
            try ConversationExpectationResolver.resolve(
                .init(derive: derive), searchableSources: [.appleMail: sources], databaseURL: url,
                timeZone: XCTUnwrap(TimeZone(identifier: "UTC"))
            )
        }
        XCTAssertEqual(try resolve(.init(operation: .count, connector: "appleMail")).count, 3)
        XCTAssertEqual(try resolve(.init(operation: .count, connector: "appleMail", from: "2041-03-12", date: "sentDate")).count, 2)
        XCTAssertEqual(try resolve(.init(operation: .count, connector: "appleMail", from: "2041-03-10", to: "2041-03-11", date: "sentDate")).count, 1)
        XCTAssertEqual(try resolve(.init(operation: .count, connector: "appleMail", having: ["mailbox": "Trash"])).count, 0)
        let newest = try resolve(.init(operation: .newest, connector: "appleMail"))
        XCTAssertEqual(newest.all, ["Offer 2"])
        XCTAssertEqual(newest.relevantTitles, ["Offer 2"])
        XCTAssertEqual(try resolve(.init(operation: .oldest, connector: "appleMail")).all, ["Offer 0"])
        XCTAssertThrowsError(try resolve(.init(operation: .count, connector: "appleMail", from: "March")))
        XCTAssertThrowsError(try resolve(.init(operation: .count, connector: "nowhere")))
    }

    func testThePinnedClockReachesTheTasksOfAQuestionAndNothingElse() async throws {
        let pinned = Date(timeIntervalSince1970: 2_246_000_000)
        let inside = await PipelineClock.$pinned.withValue(pinned) {
            await Task { (PipelineClock.now, DatePhraseResolver().currentDate, LocalSystemProfileProvider().currentProfile().currentDate) }.value
        }
        XCTAssertEqual(inside.0, pinned)
        XCTAssertEqual(inside.1, pinned)
        XCTAssertEqual(inside.2, pinned)
        XCTAssertLessThan(abs(PipelineClock.now.timeIntervalSinceNow), 5)
    }
}

/// Answers every chat request with what `reply` returns for its messages;
/// `nil` never answers. Records the requests.
final class ConversationScriptedProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let loadMilliseconds: Int
    private let reply: @Sendable ([InferenceChatMessage]) -> String?
    private var sent = [[InferenceChatMessage]]()

    init(loadMilliseconds: Int = 20, reply: @escaping @Sendable ([InferenceChatMessage]) -> String?) {
        self.loadMilliseconds = loadMilliseconds
        self.reply = reply
    }

    var requests: [[InferenceChatMessage]] { lock.withLock { sent } }

    func status() async -> InferenceProviderStatus {
        .ready(models: ["qwen3:8b", "nomic-embed-text"].map { .init(name: $0, size: nil, parameterSize: nil, quantization: nil) })
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in .init(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> { AsyncThrowingStream { $0.finish() } }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        lock.withLock { sent.append(messages) }
        let answer = reply(messages)
        let completion = ChatCompletion(doneReason: "stop", promptTokens: 100, answerTokens: 10, loadMilliseconds: loadMilliseconds)
        return AsyncThrowingStream { continuation in
            guard let answer else { return }
            continuation.yield(.token(answer))
            continuation.yield(.finished(completion))
            continuation.finish()
        }
    }
}
