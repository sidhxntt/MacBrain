import Foundation
import XCTest
@testable import MacBrain

/// Follow-up questions and attached context, exercised through the whole
/// responder over an indexed fixture. The fixture is ordinary prose: a
/// follow-up shares no distinctive word with the note that answers it.
final class FollowUpRetrievalTests: XCTestCase {
    private static let plumberQuestion = "What did the plumber quote for the kitchen sink repair?"
    private static let plumberAnswer = "He quoted 480 dollars, as the model paraphrased it. [S1]"

    private var directory: URL?

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        super.tearDown()
    }

    func testPronounFollowUpIsAnsweredFromFreshlyRetrievedSourceText() async throws {
        let fixture = try await makeFixture(answers: [Self.plumberAnswer, "He is coming on Thursday. [S1]"])
        var history = [ChatMessage]()
        _ = try await fixture.ask(Self.plumberQuestion, history: &history)

        let ownWords = await fixture.repository.searchLexicalEvidence("When is he coming?")
        XCTAssertEqual(
            ownWords.evidence.first?.sourceTitle,
            "Sunday lunch",
            "On its own the follow-up finds a different note, so only the merged query can answer it."
        )

        let answer = try await fixture.ask("When is he coming?", history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertTrue(trace.retrievalRan, "A follow-up runs retrieval instead of reusing the previous answer.")
        XCTAssertEqual(trace.candidates.first?.documentTitle, "Plumber quote")
        XCTAssertEqual(trace.evidence.first?.item.documentTitle, "Plumber quote")
        XCTAssertNotNil(trace.evidence.first?.item.documentID)
        XCTAssertEqual(trace.citations.map(\.item.documentTitle), ["Plumber quote"])
        XCTAssertTrue(answer.contains("### Sources"))

        let evidencePrompt = try XCTUnwrap(fixture.provider.lastSystemPrompt)
        XCTAssertTrue(evidencePrompt.contains("booked for Thursday"), "The model reads the note itself.")
        XCTAssertFalse(
            evidencePrompt.contains("as the model paraphrased it"),
            "The previous answer's text is never passed as evidence."
        )
        let vectorQuery = try XCTUnwrap(fixture.provider.embeddingInputs.last).lowercased()
        XCTAssertTrue(vectorQuery.contains("plumber") && vectorQuery.contains("coming"))
    }

    func testSelfContainedQuestionAfterACitedAnswerIsSearchedOnItsOwn() async throws {
        let fixture = try await makeFixture(answers: [Self.plumberAnswer, "It is on 14 March. [S1]"])
        var history = [ChatMessage]()
        _ = try await fixture.ask(Self.plumberQuestion, history: &history)
        XCTAssertFalse(try XCTUnwrap(history.last).groundingChunkIDs.isEmpty)

        _ = try await fixture.ask("When is my dentist appointment?", history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertTrue(trace.retrievalRan)
        XCTAssertEqual(
            Set(trace.candidates.map(\.documentTitle)),
            ["Dentist", "Carpool", "Insurance"],
            "Other notes mention a dentist too; the search has to rank the right one first."
        )
        XCTAssertEqual(trace.candidates.first?.documentTitle, "Dentist")
        XCTAssertEqual(trace.evidence.first?.item.documentTitle, "Dentist")
        XCTAssertFalse(
            trace.evidence.contains { $0.item.documentTitle == "Plumber quote" },
            "Neither the previous question nor the chunks its answer cited reach a new topic."
        )
        XCTAssertEqual(trace.citations.map(\.item.documentTitle), ["Dentist"])
        let evidencePrompt = try XCTUnwrap(fixture.provider.lastSystemPrompt)
        XCTAssertTrue(evidencePrompt.contains("14 March"))
        XCTAssertFalse(evidencePrompt.contains("Harbor Plumbing"))
        XCTAssertFalse(evidencePrompt.contains("as the model paraphrased it"))
        let vectorQuery = try XCTUnwrap(fixture.provider.embeddingInputs.last).lowercased()
        XCTAssertFalse(vectorQuery.contains("plumber"), "The search is for the new question only.")
    }

    func testFollowUpKeepsAtMostTwoCitedChunksTheFreshSearchMissed() async throws {
        let fixture = try await makeFixture(answers: ["He is coming on Thursday. [S1]"])
        let plumber = try await fixture.chunkID(titled: "Plumber quote")
        let bookClub = try await fixture.chunkID(titled: "Book club")
        let dentist = try await fixture.chunkID(titled: "Dentist")
        // The earlier question shares no word with the note its answer cited,
        // as when the note was found by meaning rather than by keyword.
        var history = [
            ChatMessage(role: .user, text: "In my notes, what did the tradesman charge?"),
            ChatMessage(
                role: .assistant,
                text: "He charged 480 dollars. [S1]\n\n### Sources\n- [S1] [appleNotes] Plumber quote",
                groundingSourceIDs: ["S1"],
                groundingChunkIDs: [plumber, bookClub, dentist]
            ),
        ]

        _ = try await fixture.ask("When is he coming?", history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.plan, .evidenceSearch(scope: [.appleNotes]))
        XCTAssertEqual(
            trace.evidence.map(\.item.documentTitle),
            ["Plumber quote", "Book club", "Sunday lunch"],
            "What the follow-up points back to leads: two cited chunks, the third is dropped, then fresh evidence."
        )
        XCTAssertEqual(trace.evidence.map(\.citationID), ["S1", "S2", "S3"])
        XCTAssertTrue(trace.evidence.allSatisfy { $0.item.documentID != nil && $0.item.sourceID != nil })
        XCTAssertEqual(
            trace.candidates.map(\.documentTitle),
            ["Sunday lunch"],
            "Candidates are what the search ranked; carried chunks are evidence only."
        )
        XCTAssertEqual(trace.citations.map(\.item.documentTitle), ["Plumber quote"])
        let evidencePrompt = try XCTUnwrap(fixture.provider.lastSystemPrompt)
        XCTAssertTrue(evidencePrompt.contains("booked for Thursday"))
        XCTAssertFalse(evidencePrompt.contains("He charged 480 dollars"))
        XCTAssertEqual(try XCTUnwrap(history.last).groundingChunkIDs, [plumber])
    }

    func testFollowUpWhoseFreshSearchFindsNothingAcceptableStillReadsTheCitedSource() async throws {
        let fixture = try await makeFixture(answers: ["He is coming on Thursday. [S1]"])
        var history = [
            ChatMessage(role: .user, text: "What did the tradesman charge?"),
            ChatMessage(
                role: .assistant,
                text: "He charged 480 dollars. [S1]\n\n### Sources\n- [S1] [appleNotes] Plumber quote",
                groundingSourceIDs: ["S1"],
                groundingChunkIDs: [try await fixture.chunkID(titled: "Plumber quote")]
            ),
        ]

        _ = try await fixture.ask("When is he coming?", history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.plan, .evidenceSearch(scope: nil))
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertEqual(
            trace.evidence.map(\.item.documentTitle),
            ["Plumber quote"],
            "The weak keyword match is rejected; the note the previous answer cited is still read."
        )
        XCTAssertEqual(trace.candidates.map(\.documentTitle), ["Sunday lunch"])
        let evidencePrompt = try XCTUnwrap(fixture.provider.lastSystemPrompt)
        XCTAssertTrue(evidencePrompt.contains("booked for Thursday"))
        XCTAssertTrue(
            evidencePrompt.contains("Retrieval confidence: low"),
            "Evidence that is only carried over is not presented as a confident match."
        )
        XCTAssertFalse(evidencePrompt.contains("He charged 480 dollars"))
    }

    func testFollowUpWithoutASourceOfItsOwnStaysInThePreviousQuestionsSource() async throws {
        let fixture = try await makeFixture(answers: ["It is due on the last day of April. [S1]"])
        var history = [
            ChatMessage(role: .user, text: "What does my email say about the Harbor Plumbing invoice?"),
            ChatMessage(
                role: .assistant,
                text: "It bills 480 dollars. [S1]\n\n### Sources\n- [S1] [appleMail] Invoice",
                groundingSourceIDs: ["S1"],
                groundingChunkIDs: [try await fixture.chunkID(titled: "Invoice")]
            ),
        ]

        _ = try await fixture.ask("When is it due?", history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.plan, .evidenceSearch(scope: [.appleMail]))
        XCTAssertEqual(trace.evidence.map(\.item.documentTitle), ["Invoice"])
        XCTAssertEqual(Set(trace.candidates.map(\.connectorKind)), ["appleMail"])
    }

    func testCitedChunksOutsideTheFollowUpsExplicitSourceAreNotCarriedOver() async throws {
        let fixture = try await makeFixture(answers: ["Your note says 480 dollars. [S1]"])
        var history = [
            ChatMessage(role: .user, text: "What did Harbor Plumbing invoice?"),
            ChatMessage(
                role: .assistant,
                text: "It bills 480 dollars. [S1]\n\n### Sources\n- [S1] [appleMail] Invoice",
                groundingSourceIDs: ["S1"],
                groundingChunkIDs: [try await fixture.chunkID(titled: "Invoice")]
            ),
        ]

        _ = try await fixture.ask("What about in my notes?", history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.plan, .evidenceSearch(scope: [.appleNotes]))
        XCTAssertEqual(trace.evidence.first?.item.documentTitle, "Plumber quote")
        XCTAssertEqual(Set(trace.evidence.map(\.item.connectorKind)), ["appleNotes"])
        XCTAssertEqual(Set(trace.candidates.map(\.connectorKind)), ["appleNotes"])
        XCTAssertFalse(try XCTUnwrap(fixture.provider.lastSystemPrompt).contains("last day of April"))
    }

    func testGeneralKnowledgeQuestionAfterACitedAnswerSeesNoLocalContent() async throws {
        let questions = [
            "What is Kubernetes?",
            "What is Kubernetes and how does it work?",
            "What is Docker and why is it popular?",
            "What is Gmail and how does it work?",
            "What does it mean to be idempotent?",
            "How long does it take to fly to Tokyo?",
            "Is it safe to eat raw eggs?",
            "Does it rain a lot in Seattle?",
            "Is it true that the earth is flat?",
            "How do they make cheese?",
            "Tell me more about black holes",
        ]
        // Text that exists only in the indexed sources or in the cited answer.
        let localText = [
            "Harbor Plumbing", "480 dollars", "booked for Thursday", "as the model paraphrased it",
            "staging workloads", "last day of April",
        ]

        for question in questions {
            let fixture = try await makeFixture(answers: [Self.plumberAnswer, "A general answer."])
            var history = [ChatMessage]()
            _ = try await fixture.ask(
                "In my notes, what did the plumber quote for the kitchen sink repair?",
                history: &history
            )
            XCTAssertFalse(try XCTUnwrap(history.last).groundingChunkIDs.isEmpty, "The cited chunks are stored.")

            let answer = try await fixture.ask(question, history: &history)

            let trace = try XCTUnwrap(fixture.traces.last)
            XCTAssertEqual(trace.plan, .evidenceSearch(scope: nil), question)
            XCTAssertTrue(trace.evidence.isEmpty, question)
            XCTAssertEqual(trace.terminal, "ready", question)
            XCTAssertEqual(answer, "A general answer.", question)
            XCTAssertEqual(try XCTUnwrap(history.last).groundingChunkIDs, [], question)
            let sent = fixture.provider.lastMessages
            XCTAssertEqual(sent.last, .user(question))
            for text in localText {
                XCTAssertFalse(sent.contains { $0.content.contains(text) }, "\(question) was sent \(text)")
            }
        }
    }

    func testCitedChunksOfARevokedSourceAreNotCarriedOver() async throws {
        let fixture = try await makeFixture(answers: [])
        let invoice = try await fixture.chunkID(titled: "Invoice")
        let plumber = try await fixture.chunkID(titled: "Plumber quote")
        let cited = await fixture.repository.citedEvidence(chunkIDs: [invoice, plumber, UUID()])
        XCTAssertEqual(cited.evidence.map(\.sourceTitle), ["Invoice", "Plumber quote"])
        XCTAssertEqual(cited.evidence.map(\.citationID), ["S1", "S2"])
        XCTAssertEqual(cited.rankedCandidates.map(\.chunkID), [invoice, plumber])

        let scoped = await fixture.repository.citedEvidence(
            chunkIDs: [invoice, plumber],
            sourceKinds: [.appleNotes]
        )
        XCTAssertEqual(scoped.evidence.map(\.sourceTitle), ["Plumber quote"])

        var mail = fixture.mail
        mail.status = .needsAuthorization
        try await fixture.repository.save(mail)

        let afterRevocation = await fixture.repository.citedEvidence(chunkIDs: [invoice, plumber])
        XCTAssertEqual(afterRevocation.evidence.map(\.sourceTitle), ["Plumber quote"])
    }

    func testAttachedContextIsNeitherRoutedOnNorSearched() async throws {
        let fixture = try await makeFixture(answers: ["A short summary."])
        // Routed on, this text would count notes; searched, it would find two.
        let context = "Clipboard: How many notes do I have? Harbor Plumbing kitchen sink, dentist appointment."
        var history = [ChatMessage]()

        let answer = try await fixture.ask("Summarize this", attachedContext: context, history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.plan, .evidenceSearch(scope: nil))
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertTrue(trace.candidates.isEmpty)
        XCTAssertTrue(trace.evidence.isEmpty)
        XCTAssertEqual(answer, "A short summary.")
        XCTAssertTrue(fixture.provider.embeddingInputs.isEmpty)

        let messages = fixture.provider.lastMessages
        XCTAssertEqual(
            messages.last,
            .user("Summarize this\n\n\(ChatRequest.attachedContextLabel)\n\(context)"),
            "The model still receives the context, labelled as provided by the user."
        )
        XCTAssertTrue(ChatRequest.attachedContextLabel.contains("User-provided context"))
        XCTAssertFalse(try XCTUnwrap(fixture.provider.lastSystemPrompt).contains("Harbor Plumbing"))
    }

    func testAttachedContextDoesNotChangeWhatAQuestionRetrieves() async throws {
        let fixture = try await makeFixture(answers: [Self.plumberAnswer])
        let context = "Selected text: dentist appointment, cleaning with Dr. Rao"
        var history = [ChatMessage]()

        _ = try await fixture.ask(Self.plumberQuestion, attachedContext: context, history: &history)

        let trace = try XCTUnwrap(fixture.traces.last)
        XCTAssertEqual(trace.evidence.map(\.item.documentTitle), ["Plumber quote"])
        XCTAssertFalse(trace.candidates.contains { $0.documentTitle == "Dentist" })
        XCTAssertFalse(fixture.provider.embeddingInputs.isEmpty)
        XCTAssertFalse(fixture.provider.embeddingInputs.contains { $0.lowercased().contains("dentist") })
        XCTAssertTrue(try XCTUnwrap(fixture.provider.lastMessages.last?.content).hasSuffix(context))
        XCTAssertEqual(history.first?.text, Self.plumberQuestion, "History keeps the question, not the context.")
    }

    private func makeFixture(answers: [String]) async throws -> FollowUpFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-follow-up-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        return try await FollowUpFixture(directory: directory, answers: answers)
    }
}

private struct FollowUpFixture {
    let repository: LocalSourceRepository
    let provider: FollowUpProbeProvider
    let traces = EvalTraceBox()
    let mail: ConnectorRecord
    private let responder: StreamingChatResponder

    init(directory: URL, answers: [String]) async throws {
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()

        let notes = Self.verified(.appleNotes, name: "Home")
        _ = try await repository.commitSourceGeneration(record: notes, documents: [
            Self.document(notes, "Plumber quote", """
            Dev from Harbor Plumbing quoted 480 dollars to repair the kitchen sink. \
            The visit is booked for Thursday at nine in the morning.
            """),
            Self.document(notes, "Sunday lunch", """
            Grandma is coming over on Sunday. She is coming at noon and is bringing dessert.
            """),
            Self.document(notes, "Dentist", """
            Dentist appointment for a cleaning with Dr. Rao on 14 March at three in the afternoon.
            """),
            Self.document(notes, "Book club", """
            The group picked a novel about lighthouse keepers for the autumn.
            """),
            // Mention a dentist without being about the appointment.
            Self.document(notes, "Carpool", """
            Maya's dad is a dentist. The dentist drives the school run on Fridays.
            """),
            Self.document(notes, "Insurance", """
            The dental plan pays for two visits a year when the dentist is in network.
            """),
            // Matches a general-knowledge question by keyword.
            Self.document(notes, "Cluster", """
            Our Kubernetes cluster runs the staging workloads.
            """),
        ])
        let mail = Self.verified(.appleMail, name: "Inbox")
        _ = try await repository.commitSourceGeneration(record: mail, documents: [
            Self.document(mail, "Invoice", """
            Harbor Plumbing invoice for 480 dollars. Payment is due on the last day of April.
            """),
        ])

        let provider = FollowUpProbeProvider(answers: answers)
        let traces = traces
        self.repository = repository
        self.provider = provider
        self.mail = mail
        responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            retrievalTrace: { traces.record($0) }
        )
    }

    /// Asks one question and extends `history` the way `ChatStore` does.
    func ask(
        _ question: String,
        attachedContext: String = "",
        history: inout [ChatMessage]
    ) async throws -> String {
        let grounding = AnswerGroundingRecorder()
        var answer = ""
        for try await token in responder.stream(ChatRequest(
            question: question,
            attachedContext: attachedContext,
            conversation: history,
            grounding: grounding
        )) {
            answer.append(token)
        }
        history += [
            ChatMessage(role: .user, text: question),
            ChatMessage(role: .assistant, text: answer).groundedAsAnswer(citedChunkIDs: grounding.chunkIDs),
        ]
        return answer
    }

    func chunkID(titled title: String) async throws -> UUID {
        let found = await repository.searchLexicalEvidence(title, limit: 6)
        return try XCTUnwrap(found.rankedCandidates.first { $0.documentTitle == title }?.chunkID)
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

/// Answers in order and records what it was asked.
private final class FollowUpProbeProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String]
    private var chatCalls = [[InferenceChatMessage]]()
    private var embedded = [String]()

    init(answers: [String]) {
        self.answers = answers
    }

    var lastMessages: [InferenceChatMessage] {
        lock.withLock { chatCalls.last ?? [] }
    }

    var lastSystemPrompt: String? {
        lastMessages.first { $0.role == .system }?.content
    }

    var embeddingInputs: [String] {
        lock.withLock { embedded }
    }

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
        lock.withLock { embedded.append(contentsOf: input) }
        return input.map { _ in InferenceEmbedding(values: [1, 0]) }
    }

    func pull(model: String) -> AsyncThrowingStream<OllamaPullProgress, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
