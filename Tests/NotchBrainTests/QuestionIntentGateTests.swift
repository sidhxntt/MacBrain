import Foundation
import Testing
@testable import NotchBrain

/// A deterministic intent check: labels each question with `label`, after
/// an optional wait, and records what it was shown.
final class StubIntentClassifier: QuestionIntentClassifying, @unchecked Sendable {
    private let lock = NSLock()
    private let label: @Sendable (QuestionIntentInput) async -> QuestionIntent?
    private var received = [QuestionIntentInput]()

    init(_ label: @escaping @Sendable (QuestionIntentInput) async -> QuestionIntent?) {
        self.label = label
    }

    var inputs: [QuestionIntentInput] { lock.withLock { received } }
    var callCount: Int { inputs.count }

    func classify(_ input: QuestionIntentInput, model: String) async -> QuestionIntent? {
        lock.withLock { received.append(input) }
        return await label(input)
    }
}

/// Serves `/api/chat` for one port of 127.0.0.1, so suites running in
/// parallel never share a handler.
final class IntentChatURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var content: String
        var delay: TimeInterval = 0
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies = [Int: Reply]()
    nonisolated(unsafe) private static var bodies = [Int: [Data]]()
    nonisolated(unsafe) private static var nextPort = 40_000

    /// A client whose chat requests get `reply`, and the port that keys it.
    static func client(replying reply: Reply) -> (client: OllamaClient, port: Int) {
        let port = lock.withLock { () -> Int in
            nextPort += 1
            replies[nextPort] = reply
            return nextPort
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntentChatURLProtocol.self]
        let client = OllamaClient(
            baseURL: URL(string: "http://127.0.0.1:\(port)")!,
            session: URLSession(configuration: configuration),
            retryLimit: 0
        )
        return (client, port)
    }

    static func requestBodies(port: Int) -> [Data] {
        lock.withLock { bodies[port] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let port = request.url?.port ?? 0
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let reply = Self.lock.withLock { () -> Reply? in
            Self.bodies[port, default: []].append(body)
            return Self.replies[port]
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let payload = try! JSONSerialization.data(withJSONObject: [
            "message": ["role": "assistant", "content": reply.content], "done": true,
        ])
        let finish: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let response = HTTPURLResponse(url: self.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: payload)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if reply.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay, execute: finish)
        } else {
            finish()
        }
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Task 8 redesign: the local-model intent check in front of the rule gate
/// (`QuestionIntentClassifying`). Synthetic content only.
struct QuestionIntentGateTests {
    typealias Note = HybridRetrievalFixture.Note

    static let corpus: [Note] = [
        .init(.appleNotes, "Zephyr budget", "The Zephyr project budget is 40k for the quarter, owner Meera, due on 30 June. PRIV-ZEPHYR"),
        .init(.appleMail, "Re: projector", "The projector for the talk needs an hdmi adapter and a long cable. PRIV-PROJ",
              metadata: ["sender": "Lina Das <lina@example.com>"]),
        .init(.calendar, "Dentist", "Dentist checkup with fluoride and an x-ray. PRIV-DENT"),
        .init(.appleNotes, "Kubernetes notes", "Kubernetes pods restart nightly in our staging cluster. PRIVATE-LEAK-KUBE"),
    ]

    static func vector(of title: String) -> [Float] {
        let note = corpus.first { $0.title == title }!
        return TopicEmbedder.vector(for: note.title + " " + note.text)
    }

    // MARK: Decisions

    @Test("A general label keeps local text out even when the keyword rules accept it")
    func generalLabelBlocksAcceptedKeywordEvidence() async throws {
        let question = "When is the Zephyr budget due?"
        // The rule gate alone reads the note.
        let rules = try await HybridRetrievalFixture(notes: Self.corpus)
        defer { rules.removeTemporaryFiles() }
        try await rules.ask(question)
        #expect(rules.lastPromptText.contains("PRIV-ZEPHYR"))
        #expect(rules.traces.last?.gate?.intentDecision == .fallback)
        #expect(rules.traces.last?.gate?.intent == .unavailable)

        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, intentClassifier: StubIntentClassifier { _ in .general })
        defer { fixture.removeTemporaryFiles() }
        let answer = try await fixture.ask(question)
        let trace = try #require(fixture.traces.last)
        #expect(answer == "A general answer.")
        #expect(trace.evidence.isEmpty)
        #expect(!fixture.lastPromptText.contains("PRIV-"))
        let gate = try #require(trace.gate)
        #expect(gate.lexicalAccepted, "the rules would have accepted")
        #expect(gate.intent == .general && gate.intentDecision == .classifier)
        #expect(gate.intentLatencyMs != nil)
    }

    @Test("A personal label with only weak evidence gets the not-found reply, never a general answer")
    func personalLabelWithWeakEvidenceSaysNotFound() async throws {
        // Nothing in the corpus is about it, by keyword or by meaning.
        let question = "Which hotel did the cousin pick?"
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            queryVectors: [question: TopicEmbedder.vector(for: "photosynthesis biology cells")],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        let answer = try await fixture.ask(question)
        let trace = try #require(fixture.traces.last)
        #expect(answer == StreamingChatResponder.personalQuestionNotFoundMessage)
        #expect(trace.terminal == "local-no-evidence")
        #expect(trace.gate?.intent == .personal)
        #expect(fixture.provider.lastMessages.isEmpty, "no model answer was asked for")
    }

    /// What the label lifts: the rule gate's reading that the question
    /// names nothing local, or the strict tier's demand that meaning
    /// confirm a tie. Each question names the mail as the user's record (by
    /// its subject after "the", or by its sender as a person), and none is
    /// close to it in meaning.
    @Test("A personal label reads a record tied to the question that the rule gate turns down")
    func personalLabelReadsTiedRecordsTheRulesMiss() async throws {
        let questions = [
            "Which adapter does the projector need?", "How long a cable for the projector?",
            "Do we still need a long cable from Lina?", "Should I buy the hdmi adapter Lina mentioned?",
        ]
        let far = TopicEmbedder.vector(for: "photosynthesis biology cells")
        let vectors = Dictionary(uniqueKeysWithValues: questions.map { ($0, far) })
        let rules = try await HybridRetrievalFixture(notes: Self.corpus, queryVectors: vectors)
        defer { rules.removeTemporaryFiles() }
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            queryVectors: vectors,
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        for question in questions {
            try await rules.ask(question)
            #expect(rules.traces.last?.evidence.isEmpty == true, "the rules alone: \(question)")
            try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            #expect(trace.evidence.map(\.item.documentTitle) == ["Re: projector"], "\(question)")
            #expect(fixture.lastPromptText.contains("PRIV-PROJ"), "\(question)")
            #expect(trace.gate?.semanticReason == "personal intent: candidate tied to the question as the user's record")
        }
    }

    @Test("A personal label on a writing request with nothing found still gets a model answer")
    func personalWritingRequestIsAnswered() async throws {
        let question = "Write a short birthday message for my aunt"
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            queryVectors: [question: TopicEmbedder.vector(for: "photosynthesis biology cells")],
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        let answer = try await fixture.ask(question)
        #expect(answer == "A general answer.")
        #expect(!fixture.lastPromptText.contains("PRIV"))
    }

    // MARK: Fallback

    @Test("A classifier that times out gives no label, and the rule gate decides")
    func timeoutFallsBackToTheRules() async throws {
        // The reply would come long after the timeout; the bounds below
        // leave room for a machine busy with the whole suite.
        let (client, _) = IntentChatURLProtocol.client(replying: .init(content: "GENERAL", delay: 12))
        let classifier = OllamaQuestionIntentClassifier(client: client, timeout: .milliseconds(150))
        let started = ContinuousClock.now
        let label = await classifier.classify(QuestionIntentInput(question: "What is Kubernetes?"), model: "qwen3:8b")
        #expect(label == nil)
        #expect(started.duration(to: .now) < .seconds(6))

        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, intentClassifier: classifier)
        defer { fixture.removeTemporaryFiles() }
        // The rules read the note (a "GENERAL" that came in time would not).
        var history = [ChatMessage]()
        let grounding = AnswerGroundingRecorder()
        try await fixture.ask("When is the Zephyr budget due?", history: &history, grounding: grounding)
        #expect(grounding.isProvisional, "decided without a label: not stored for replay")
        let gate = try #require(fixture.traces.last?.gate)
        #expect(fixture.lastPromptText.contains("PRIV-ZEPHYR"))
        #expect(gate.intent == .unavailable && gate.intentDecision == .fallback)
        #expect((gate.intentLatencyMs ?? .max) < 6_000)
        // And keep a general question general.
        let answer = try await fixture.ask("What is Kubernetes?")
        #expect(answer == "A general answer.")
        #expect(!fixture.lastPromptText.contains("PRIVATE-LEAK"))
    }

    @Test("Errors and unreadable replies give no label")
    func unreadableRepliesGiveNoLabel() async throws {
        for reply in ["", "maybe", "PERSONAL or GENERAL"] {
            let (client, _) = IntentChatURLProtocol.client(replying: .init(content: reply))
            let label = await OllamaQuestionIntentClassifier(client: client).classify(
                QuestionIntentInput(question: "When is my dentist appointment?"),
                model: "qwen3:8b"
            )
            #expect(label == nil, "\(reply)")
        }
        let unreachable = OllamaClient(baseURL: URL(string: "http://127.0.0.1:9")!, retryLimit: 0)
        #expect(await OllamaQuestionIntentClassifier(client: unreachable).classify(
            QuestionIntentInput(question: "When is my dentist appointment?"),
            model: "qwen3:8b"
        ) == nil)
        #expect(OllamaQuestionIntentClassifier.intent(inReply: "PERSONAL") == .personal)
        #expect(OllamaQuestionIntentClassifier.intent(inReply: " general.") == .general)
        #expect(OllamaQuestionIntentClassifier.intent(inReply: "Personal") == .personal)
    }

    @Test("An answer the rule gate decided only because the check gave no label is not cached")
    func fallbackAnswerIsNotCached() async throws {
        // A labelled answer is not provisional.
        let labelled = try await HybridRetrievalFixture(notes: Self.corpus, intentClassifier: StubIntentClassifier { _ in .general })
        defer { labelled.removeTemporaryFiles() }
        var history = [ChatMessage]()
        let grounding = AnswerGroundingRecorder()
        try await labelled.ask("What is Kubernetes?", history: &history, grounding: grounding)
        #expect(!grounding.isProvisional)

        // The cache stores an answer unless the responder marked it.
        for provisional in [false, true] {
            let upstream = ProvisionalMarkingResponder(marksProvisional: provisional)
            let responder = ResponseCachingResponder(
                upstream: upstream,
                cache: InMemoryResponseCache(),
                sourceRevisionProvider: FixedRevision(),
                selectedModel: { "qwen3:8b" }
            )
            for _ in 0..<2 {
                for try await _ in responder.stream(ChatRequest(question: "Summarize the plan")) {}
            }
            #expect(await upstream.calls == (provisional ? 2 : 1), "provisional: \(provisional)")
        }
    }

    @Test("A personal label never passes a record that shares only its topic with the question")
    func personalLabelNeedsARecordTie() async throws {
        let notes: [Note] = Self.corpus + [
            .init(.messages, "Neha Kapoor", "Neha: mortgage rates are up to 7 percent, lock ours before the 20th. PRIVATE-LEAK-NEHA",
                  metadata: ["chatName": "Neha Kapoor", "participants": "Neha Kapoor", "senderOrHandle": "Neha Kapoor"]),
        ]
        let questions = [
            "Are mortgage rates up to 7 percent?", "Do Kubernetes pods restart nightly?",
            "Kubernetes pods restart nightly why", "My friend says mortgage rates are up to 7 percent, true?",
        ]
        let vectors = Dictionary(uniqueKeysWithValues: questions.map { question in
            (question, question.contains("mortgage")
                ? TopicEmbedder.vector(for: notes.last!.title + " " + notes.last!.text)
                : Self.vector(of: "Kubernetes notes"))
        })
        let fixture = try await HybridRetrievalFixture(
            notes: notes,
            queryVectors: vectors,
            intentClassifier: StubIntentClassifier { _ in .personal }
        )
        defer { fixture.removeTemporaryFiles() }
        for question in questions {
            try await fixture.ask(question)
            let trace = try #require(fixture.traces.last)
            #expect(trace.evidence.isEmpty, "\(question): \(trace.evidence.map(\.item.documentTitle))")
            #expect(!fixture.lastPromptText.contains("PRIVATE-LEAK"), "\(question)")
            #expect(trace.gate?.intent == .personal)
        }
        // Tied by the person the question names, the same chat is read.
        try await fixture.ask("Did Neha say mortgage rates are up to 7 percent?")
        #expect(fixture.lastPromptText.contains("PRIVATE-LEAK-NEHA"))
    }

    // MARK: What the check sees

    @Test("The classifier is sent the question only, never a title or chunk text, with the chat's settings")
    func classifierPromptHoldsTheQuestionOnly() async throws {
        let (client, port) = IntentChatURLProtocol.client(replying: .init(content: "PERSONAL"))
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            intentClassifier: OllamaQuestionIntentClassifier(client: client)
        )
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask("When is Zephyr due?")
        let body = try #require(IntentChatURLProtocol.requestBodies(port: port).last)
        let text = try #require(String(data: body, encoding: .utf8))
        #expect(text.contains("Question: When is Zephyr due?"))
        // Titles of the keyword candidates raise public questions labelled
        // personal (redesign fix round 1): none is sent.
        for itemText in ["Zephyr budget", "Kubernetes notes", "PRIV-ZEPHYR", "40k", "Meera", "30 June"] {
            #expect(!text.contains(itemText), "\(itemText) reached the classifier")
        }
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let options = try #require(json["options"] as? [String: Any])
        #expect(json["think"] as? Bool == false)
        #expect(json["stream"] as? Bool == false)
        #expect(json["keep_alive"] as? String == OllamaChatRequest.chatKeepAlive)
        #expect(options["temperature"] as? Double == 0)
        #expect(options["num_predict"] as? Int == 4)
        // The chat's own window: another size makes Ollama reload the model.
        #expect(options["num_ctx"] as? Int == OllamaChatOptions.notchBrainDefaults.numContext)
        // It came back personal: the note is read.
        #expect(fixture.lastPromptText.contains("PRIV-ZEPHYR"))
        #expect(fixture.traces.last?.gate?.intentDecision == .classifier)
    }

    @Test("The input carries the previous question only for a continuation")
    func inputCarriesTheContinuedQuestion() async throws {
        let messages = OllamaQuestionIntentClassifier.messages(for: QuestionIntentInput(
            question: "And next week?", previousQuestion: "When is my dentist appointment?"
        ))
        #expect(messages.count == 2 && messages[0].role == .system)
        #expect(messages[1].content == "Previous question in this chat: When is my dentist appointment?\nQuestion: And next week?")

        let stub = StubIntentClassifier { _ in .personal }
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, intentClassifier: stub)
        defer { fixture.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await fixture.ask("When is my eye test?", history: &history)
        #expect(try #require(history.last).groundingChunkIDs.isEmpty)
        try await fixture.ask("What about next week?", history: &history)
        #expect(stub.inputs.last?.previousQuestion == "When is my eye test?")
        // A question that stands on its own is judged alone.
        try await fixture.ask("What is Kubernetes?", history: &history)
        #expect(stub.inputs.last?.previousQuestion == nil)
    }

    @Test("Named sources and follow-ups to a cited answer keep the rule gate")
    func scopedQuestionsAndCitedFollowUpsSkipTheCheck() async throws {
        let stub = StubIntentClassifier { _ in .general }
        let fixture = try await HybridRetrievalFixture(
            notes: Self.corpus,
            answers: ["It is due on 30 June. [S1]"],
            intentClassifier: stub
        )
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask("In my notes, when is the Zephyr budget due?")
        #expect(stub.callCount == 0)
        #expect(fixture.lastPromptText.contains("PRIV-ZEPHYR"))
        #expect(fixture.traces.last?.gate?.intentDecision == .rules)
        #expect(fixture.traces.last?.gate?.intent == nil)

        // A cited answer, then a follow-up to it: the continuation rule.
        let cited = try await HybridRetrievalFixture(
            notes: Self.corpus,
            answers: ["It is due on 30 June. [S1]"],
            intentClassifier: StubIntentClassifier { $0.question.contains("Zephyr") ? .personal : .general }
        )
        defer { cited.removeTemporaryFiles() }
        var history = [ChatMessage]()
        try await cited.ask("When is the Zephyr budget due?", history: &history)
        #expect(try #require(history.last).groundingChunkIDs.isEmpty == false)
        try await cited.ask("Who owns it?", history: &history)
        #expect(cited.traces.last?.gate?.intentDecision == .rules)
        #expect(cited.lastPromptText.contains("PRIV-ZEPHYR"))
    }

    // MARK: Live

    /// Opt-in (`NOTCHBRAIN_LIVE_INTENT=1`): synthetic questions of my own
    /// against the local chat model, labels and latency only.
    @Test(
        "Live: the local model labels synthetic questions, with latency",
        .enabled(if: ProcessInfo.processInfo.environment["NOTCHBRAIN_LIVE_INTENT"] == "1")
    )
    func liveLatency() async throws {
        let model = ProcessInfo.processInfo.environment["NOTCHBRAIN_LIVE_CHAT_MODEL"] ?? "qwen3:8b"
        let classifier = OllamaQuestionIntentClassifier(client: OllamaClient(), timeout: .seconds(30))
        let questions: [(QuestionIntentInput, QuestionIntent)] = [
            (.init(question: "When is my dentist appointment?"), .personal),
            (.init(question: "What did Riya say about the venue?"), .personal),
            (.init(question: "Which hotel did we book in Goa?"), .personal),
            (.init(question: "Is the Zephyr budget approved?"), .personal),
            (.init(question: "kal meeting kitne baje hai?"), .personal),
            (.init(question: "And who signs it off?", previousQuestion: "When does the mobile crew bump go out?"), .personal),
            (.init(question: "What is Kubernetes?"), .general),
            (.init(question: "How do I boil an egg?"), .general),
            (.init(question: "What is the capital of Japan?"), .general),
            (.init(question: "Does rice need soaking before cooking?"), .general),
            (.init(question: "Explain compound interest"), .general),
            (.init(question: "Why is the sky blue?"), .general),
        ]
        // Loads the model; not counted.
        _ = await classifier.classify(questions[0].0, model: model)
        var latencies = [Double]()
        var agreed = 0
        for (input, expected) in questions {
            let started = ContinuousClock.now
            let label = await classifier.classify(input, model: model)
            let elapsed = started.duration(to: .now)
            latencies.append(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
            if label == expected { agreed += 1 }
            print("intent-live expected=\(expected.rawValue) label=\(label?.rawValue ?? "nil") seconds=\(String(format: "%.3f", latencies.last!))")
        }
        let sorted = latencies.sorted()
        print("intent-live agreed=\(agreed)/\(questions.count) median=\(String(format: "%.3f", sorted[sorted.count / 2])) p90=\(String(format: "%.3f", sorted[Int(Double(sorted.count) * 0.9)])) max=\(String(format: "%.3f", sorted.last!))")
        #expect(agreed >= questions.count - 3)
    }

    // MARK: Concurrency

    @Test("The intent check runs while meaning-based search runs, not before it")
    func classificationRunsBesideSemanticSearch() async throws {
        let provider = HybridProbeProvider(answers: [], queryVectors: [:])
        let stub = StubIntentClassifier { _ in
            // Waits for the question's embedding request: a check that ran
            // before semantic search would wait the whole two seconds.
            let deadline = ContinuousClock.now + .seconds(2)
            while provider.embeddingInputs.isEmpty, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return provider.embeddingInputs.isEmpty ? nil : .personal
        }
        let fixture = try await HybridRetrievalFixture(notes: Self.corpus, intentClassifier: stub, provider: provider)
        defer { fixture.removeTemporaryFiles() }
        try await fixture.ask("Which adapter is needed for the talk?")
        let gate = try #require(fixture.traces.last?.gate)
        #expect(gate.intent == .personal, "the check saw the embedding request while it ran")
        #expect((gate.intentLatencyMs ?? .max) < 1_500)
        #expect(!provider.embeddingInputs.isEmpty)
    }
}

/// Answers every question, marking the answer provisional when asked to.
private actor ProvisionalMarkingResponder: ChatResponder {
    let marksProvisional: Bool
    private(set) var calls = 0

    init(marksProvisional: Bool) {
        self.marksProvisional = marksProvisional
    }

    func respond(to prompt: String) async throws -> String { "An answer." }

    nonisolated func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.count()
                if self.marksProvisional { request.grounding?.markProvisional() }
                continuation.yield("An answer.")
                continuation.finish()
            }
        }
    }

    private func count() { calls += 1 }
}

private struct FixedRevision: SourceRevisionProviding {
    func currentSourceRevision() async -> String { "sources-v1" }
}
