import XCTest
@testable import MacBrain

final class NotFoundSentinelTests: XCTestCase {
    func testRecognisesTheTokenAloneHoweverTheModelWrapsIt() {
        for answer in [
            "NOT_IN_SOURCES",
            "  NOT_IN_SOURCES\n",
            "**NOT_IN_SOURCES**",
            "`NOT_IN_SOURCES`",
            "> NOT_IN_SOURCES.",
            "NOT\\_IN\\_SOURCES",
            "NOT IN SOURCES",
            "not_in_sources",
            "\"NOT_IN_SOURCES\"",
        ] {
            XCTAssertTrue(NotFoundSentinel.isReply(answer, isCited: false), answer)
        }
    }

    func testToleratesAShortRemarkAroundTheToken() {
        XCTAssertTrue(NotFoundSentinel.isReply(
            "NOT_IN_SOURCES\n\nThe sources do not mention car insurance.", isCited: false
        ))
        XCTAssertTrue(NotFoundSentinel.isReply("I checked the excerpts. NOT_IN_SOURCES", isCited: false))
        XCTAssertTrue(
            NotFoundSentinel.isReply("NOT_IN_SOURCES [S1]", isCited: true),
            "Citing the block it looked at does not turn the signal into an answer."
        )
        XCTAssertTrue(
            NotFoundSentinel.isReply("NOT_IN_SOURCES\n" + String(repeating: "Guessing. ", count: 40), isCited: false),
            "Uncited text after the signal is never shown, however long."
        )
    }

    func testAnAnswerIsNotTheSignal() {
        let longCited = String(repeating: "The engineer comes on Wednesday [S1]. ", count: 8)
        for (answer, isCited) in [
            ("The engineer comes on Wednesday [S1].", true),
            ("I could not find that.", false),
            ("That is not in sources I can see.", false),
            ("The visit is on 23 December [S1]. The price is NOT_IN_SOURCES.", true),
            ("NOT_IN_SOURCES for the price. " + longCited, true),
            (String(repeating: "Some uncited text. ", count: 20) + "NOT_IN_SOURCES", false),
            ("", false),
        ] {
            XCTAssertFalse(NotFoundSentinel.isReply(answer, isCited: isCited), answer)
        }
    }

    func testRedactingReplacesEveryFormOfTheToken() {
        XCTAssertEqual(
            NotFoundSentinel.redacting("The visit is on 23 December [S1]. The price is NOT_IN_SOURCES; the engineer's number is NOT\\_IN\\_SOURCES."),
            "The visit is on 23 December [S1]. The price is not found in the connected sources; the engineer's number is not found in the connected sources."
        )
        XCTAssertEqual(NotFoundSentinel.redacting("Nothing to change [S1]."), "Nothing to change [S1].")
        for said in ["The refund is promised [S1]. No source confirms it yet.", "It is not confirmed [S1].", "No date is given. The note was saved on 3 May [S1]."] {
            XCTAssertEqual(NotFoundSentinel.redacting(said + " **NOT_IN_SOURCES**."), said)
        }
        XCTAssertEqual(
            NotFoundSentinel.redacting("It is on 3 May [S1].\n\nNOT_IN_SOURCES"), "It is on 3 May [S1].\n\nnot found in the connected sources"
        )
    }

    func testReplyNamesTheScopeAndListsTheClosestMatchesAsCards() {
        let evidence = (1...5).map { index in
            RetrievalEvidence(
                citationID: "S\(index)", chunkID: UUID(), sourceTitle: "Note \(index)",
                sourceType: SourceConnectorKind.appleNotes.rawValue, sourcePath: "note-\(index)",
                sourceDate: nil, excerpt: "Body \(index)", startOffset: 0, endOffset: 6,
                pageNumber: nil, score: 1
            )
        }

        let reply = NotFoundSentinel.reply(evidence: evidence, scope: nil)

        XCTAssertEqual(
            reply,
            """
            I couldn't find the answer to that in your connected sources.

            ### Closest matches
            - [S1] [appleNotes] Note 1
            - [S2] [appleNotes] Note 2
            - [S3] [appleNotes] Note 3


            """
        )
        XCTAssertEqual(ChatCitationCard.parse(from: reply).map(\.title), ["Note 1", "Note 2", "Note 3"])
        XCTAssertFalse(reply.contains(NotFoundSentinel.token))
        XCTAssertTrue(
            NotFoundSentinel.reply(evidence: evidence, scope: [.appleNotes])
                .hasPrefix("I couldn't find the answer to that in Apple Notes.\n\n### Closest matches\n")
        )
        XCTAssertTrue(
            NotFoundSentinel.reply(evidence: evidence, scope: [.appleNotes, .appleMail])
                .hasPrefix("I couldn't find the answer to that in Apple Mail or Apple Notes.\n")
        )
        XCTAssertTrue(
            NotFoundSentinel.reply(evidence: evidence, scope: [.appleNotes, .appleMail, .calendar, .reminders])
                .hasPrefix("I couldn't find the answer to that in the selected connected sources.\n")
        )
        XCTAssertEqual(
            NotFoundSentinel.reply(evidence: [], scope: nil),
            "I couldn't find the answer to that in your connected sources."
        )
    }

    func testCardsUnderEitherHeadingAreParsedAndTheLaterHeadingWins() {
        let answer = "An answer [S1].\n\n### Sources\n- [S1] [folder] Plan\n\n"
        let notFound = "Not found.\n\n### Closest matches\n- [S2] [appleMail] Invoice\n\n"

        XCTAssertEqual(ChatCitationCard.parse(from: answer).map(\.citationID), ["S1"])
        XCTAssertEqual(ChatCitationCard.parse(from: notFound).map(\.citationID), ["S2"])
        XCTAssertEqual(ChatCitationCard.parse(from: answer + notFound).map(\.citationID), ["S2"])
        XCTAssertEqual(ChatCitationCard.parse(from: notFound + answer).map(\.citationID), ["S1"])
    }
}

final class NotFoundReplyTests: XCTestCase {
    private var directory: URL?

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    func testModelSignalBecomesAFixedReplyWithTheClosestMatches() async throws {
        let fixture = try await makeFixture(answers: ["NOT_IN_SOURCES"])

        let answer = try await fixture.ask("What did Harbor Plumbing charge for the roof repair?")

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "local-not-found")
        XCTAssertEqual(trace.answer, answer)
        XCTAssertTrue(answer.hasPrefix("I couldn't find the answer to that in your connected sources.\n\n### Closest matches\n- [S1]"))
        XCTAssertFalse(answer.contains(NotFoundSentinel.token))
        XCTAssertFalse(answer.contains(StreamingChatResponder.evidenceFallbackOpening))
        XCTAssertFalse(answer.contains("480 dollars"), "The reply lists records to open, not their text.")

        // The trace still holds everything the model was shown; the reply
        // lists at most the first three of them.
        let system = try XCTUnwrap(fixture.provider.lastSystemPrompt)
        XCTAssertGreaterThanOrEqual(trace.evidence.count, 2)
        XCTAssertEqual(system.components(separatedBy: "BEGIN SOURCE [").count - 1, trace.evidence.count)
        let cards = ChatCitationCard.parse(from: answer)
        XCTAssertEqual(cards.map(\.citationID), trace.evidence.prefix(3).map(\.citationID))
        XCTAssertEqual(cards.map(\.title), trace.evidence.prefix(3).map(\.item.documentTitle))
        XCTAssertEqual(fixture.grounding.chunkIDs, trace.evidence.prefix(3).map(\.item.chunkID))
    }

    func testPromptAsksForTheSignalAndNothingElse() async throws {
        let fixture = try await makeFixture(answers: ["NOT_IN_SOURCES"])

        _ = try await fixture.ask("What did Harbor Plumbing charge for the roof repair?")

        let system = try XCTUnwrap(fixture.provider.lastSystemPrompt)
        XCTAssertTrue(system.contains(
            "If the source blocks do not contain the answer, reply with exactly NOT_IN_SOURCES and nothing else"
        ))
        XCTAssertTrue(system.hasSuffix(
            "NOT_IN_SOURCES, alone, is the only reply without one; any other reply without a bracketed citation ID is discarded."
        ))
    }

    func testScopedQuestionNamesItsSource() async throws {
        let fixture = try await makeFixture(answers: ["**NOT_IN_SOURCES**\n\nThe notes do not mention a roof."])

        let answer = try await fixture.ask("Search my notes for what Harbor Plumbing charged for the roof repair")

        XCTAssertEqual(fixture.traces.last?.plan, .evidenceSearch(scope: [.appleNotes]))
        XCTAssertEqual(fixture.traces.last?.terminal, "local-not-found")
        XCTAssertTrue(answer.hasPrefix("I couldn't find the answer to that in Apple Notes.\n\n### Closest matches\n"))
        XCTAssertFalse(answer.contains("do not mention a roof"), "No model text is shown.")
        XCTAssertFalse(answer.contains(NotFoundSentinel.token))
    }

    func testUncitedAnswerThatIsNotTheSignalStillFallsBackToTheEvidence() async throws {
        let fixture = try await makeFixture(answers: ["The sources say nothing about a roof.", "They say nothing about a roof."])

        let answer = try await fixture.ask("What did Harbor Plumbing charge for the roof repair?")

        XCTAssertEqual(fixture.traces.last?.terminal, "citation-fallback")
        XCTAssertTrue(answer.hasPrefix(StreamingChatResponder.evidenceFallbackOpening))
        XCTAssertFalse(answer.contains("480 dollars"), "The reply lists records to open, not their text.")
    }

    func testCitedAnswerThatUsesTheTokenForOneDetailIsShownWithoutIt() async throws {
        // The cited sentence claims nothing every block does not hold, so
        // the support check passes whichever block ranks first.
        let fixture = try await makeFixture(answers: [
            "Harbor Plumbing worked on the kitchen sink [S1]. The roof repair price is NOT_IN_SOURCES.",
        ])

        let answer = try await fixture.ask("What did Harbor Plumbing charge for the sink and for the roof repair?")

        XCTAssertEqual(fixture.traces.last?.terminal, "ready")
        XCTAssertTrue(answer.hasPrefix(
            "Harbor Plumbing worked on the kitchen sink [S1]. The roof repair price is not found in the connected sources.\n\n### Sources\n- [S1]"
        ))
        XCTAssertFalse(answer.contains(NotFoundSentinel.token))
    }

    func testSignalNeverReachesTheCacheOrTheNextTurnsHistory() async throws {
        let fixture = try await makeFixture(answers: ["NOT_IN_SOURCES", "NOT_IN_SOURCES", "He quoted 480 dollars. [S1]"])
        let cache = RecordingResponseCache()
        let cached = ResponseCachingResponder(
            upstream: fixture.responder,
            cache: cache,
            sourceRevisionProvider: fixture.repository,
            selectedModel: { "qwen3:8b" }
        )
        let question = "What did Harbor Plumbing charge for the roof repair?"

        var first = ""
        for try await token in cached.stream(ChatRequest(question: question)) { first.append(token) }
        var second = ""
        for try await token in cached.stream(ChatRequest(question: question)) { second.append(token) }

        let stored = await cache.stored
        XCTAssertEqual(stored, [], "A \"not found\" reply is never kept for replay.")
        XCTAssertEqual(second, first, "The repeat is answered afresh, with the same fixed reply.")
        XCTAssertEqual(fixture.provider.chatCallCount, 2)
        XCTAssertFalse(first.contains(NotFoundSentinel.token))

        // The stored assistant message, as `ChatStore` keeps it.
        let history = [
            ChatMessage(role: .user, text: question),
            ChatMessage(role: .assistant, text: first).groundedAsAnswer(citedChunkIDs: fixture.grounding.chunkIDs),
        ]
        XCTAssertEqual(history[1].groundingSourceIDs, ChatCitationCard.parse(from: first).map(\.citationID))
        _ = try await fixture.ask("What about the kitchen sink?", history: history)

        let sent = fixture.provider.lastMessages
        XCTAssertTrue(
            sent.contains(.assistant("I couldn't find the answer to that in your connected sources.")),
            "History carries the fixed reply's sentence, without its list of closest matches."
        )
        XCTAssertFalse(
            sent.dropFirst().contains { $0.content.contains(NotFoundSentinel.token) },
            "Only the instructions name the token."
        )
    }

    func testNotFoundIsAnAnswerProducingTerminalForTheEval() {
        XCTAssertTrue(EvalScoring.completedTerminals.contains("local-not-found"))
        XCTAssertFalse(EvalScoring.fallbackTerminals.contains("local-not-found"))
        XCTAssertEqual(
            EvalText.prose(of: "I couldn't find the answer to that in Apple Notes.\n\n### Closest matches\n- [S1] [appleNotes] Plumber quote\n\n"),
            "I couldn't find the answer to that in Apple Notes.\n\n",
            "A closest match's title cannot satisfy an expected fact."
        )
    }

    private func makeFixture(answers: [String]) async throws -> NotFoundFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-not-found-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        return try await NotFoundFixture(directory: directory, answers: answers)
    }
}

private struct NotFoundFixture {
    let repository: LocalSourceRepository
    let provider: NotFoundProbeProvider
    let responder: StreamingChatResponder
    let traces = EvalTraceBox()
    let grounding = AnswerGroundingRecorder()

    init(directory: URL, answers: [String]) async throws {
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let notes = Self.verified(.appleNotes, name: "Home")
        _ = try await repository.commitSourceGeneration(record: notes, documents: [
            Self.document(notes, "Plumber quote", "Dev from Harbor Plumbing quoted 480 dollars to repair the kitchen sink."),
            Self.document(notes, "Plumber visit", "Harbor Plumbing is booked for Thursday at nine in the morning."),
            Self.document(notes, "Plumbing contacts", "Harbor Plumbing can be reached through the front desk."),
            Self.document(notes, "Plumbing warranty", "Harbor Plumbing guarantees the sink repair for one year."),
        ])
        let provider = NotFoundProbeProvider(answers: answers)
        let traces = traces
        self.repository = repository
        self.provider = provider
        responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            retrievalTrace: { traces.record($0) }
        )
    }

    func ask(_ question: String, history: [ChatMessage] = []) async throws -> String {
        var answer = ""
        for try await token in responder.stream(ChatRequest(
            question: question,
            conversation: history,
            grounding: grounding
        )) {
            answer.append(token)
        }
        return answer
    }

    private static func verified(_ kind: SourceConnectorKind, name: String) -> ConnectorRecord {
        ConnectorRecord(
            kind: kind,
            displayName: name,
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
    }

    private static func document(_ record: ConnectorRecord, _ title: String, _ text: String) -> ConnectorDocument {
        ConnectorDocument(
            connectorID: record.id,
            externalID: title.lowercased().replacingOccurrences(of: " ", with: "-"),
            title: title,
            text: text,
            sourceLabel: record.displayName
        )
    }
}

private final class NotFoundProbeProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String]
    private var chatCalls = [[InferenceChatMessage]]()

    init(answers: [String]) {
        self.answers = answers
    }

    var lastMessages: [InferenceChatMessage] { lock.withLock { chatCalls.last ?? [] } }
    var lastSystemPrompt: String? { lastMessages.first { $0.role == .system }?.content }
    var chatCallCount: Int { lock.withLock { chatCalls.count } }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        let answer = lock.withLock {
            chatCalls.append(messages)
            return answers.isEmpty ? "" : answers.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(answer)
            continuation.finish()
        }
    }

    func embeddings(model: String, input: [String]) async throws -> [InferenceEmbedding] {
        input.map { _ in InferenceEmbedding(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

private actor RecordingResponseCache: ResponseCaching {
    private var responses = [ResponseCacheKey: CachedResponse]()
    private(set) var stored = [String]()

    func response(for key: ResponseCacheKey) async -> CachedResponse? { responses[key] }

    func store(_ response: CachedResponse, for key: ResponseCacheKey) async {
        responses[key] = response
        stored.append(response.text)
    }
}
