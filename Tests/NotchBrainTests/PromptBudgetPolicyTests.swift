import XCTest
@testable import NotchBrain

final class PromptBudgetPolicyTests: XCTestCase {
    private let budget = PromptBudgetPolicy.standard
    private var directory: URL?

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    // MARK: - Arithmetic

    func testWorstCasePromptLeavesTheWholeAnswerAndHeadroom() {
        XCTAssertEqual(budget.contextWindowTokens, 8_192)
        XCTAssertEqual(budget.answerTokens, 1_024)
        XCTAssertEqual(budget.promptCharacters, 21_504)
        XCTAssertEqual(budget.maximumSystemCharacters, 13_800)
        XCTAssertEqual(budget.maximumAttachedTurnCharacters, 4_292)
        XCTAssertEqual(budget.minimumHistoryCharacters, 2_412)

        let worstCase = budget.maximumSystemCharacters
            + budget.maximumAttachedTurnCharacters
            + budget.reservedQuestionCharacters
            + budget.minimumHistoryCharacters
        XCTAssertEqual(worstCase, budget.promptCharacters)
        XCTAssertLessThanOrEqual(
            budget.estimatedTokens(forCharacters: worstCase) + budget.answerTokens + budget.headroomTokens,
            budget.contextWindowTokens
        )
        // Denser text than the estimate assumes still leaves the answer.
        XCTAssertLessThanOrEqual(
            Int((Double(worstCase) / 3.0).rounded(.up)) + budget.answerTokens,
            budget.contextWindowTokens
        )
        XCTAssertGreaterThanOrEqual(
            budget.minimumHistoryCharacters, 2_000,
            "Even the worst case keeps room for the previous exchange."
        )
    }

    func testModelOptionsUseTheBudgetedWindowAndAnswerLength() {
        XCTAssertEqual(OllamaChatOptions.notchBrainDefaults.numContext, budget.contextWindowTokens)
        XCTAssertEqual(OllamaChatOptions.notchBrainDefaults.numPredict, budget.answerTokens)
        XCTAssertEqual(RetrievalConfiguration().contextCharacterBudget, budget.maximumEvidenceCharacters)
        XCTAssertEqual(
            budget.maximumEvidenceCharacters,
            budget.maximumEvidenceItems * DocumentChunker().maximumUTF16Length,
            "The evidence budget is six whole chunks."
        )
    }

    func testInstructionsAndProfileStayWithinTheirShares() {
        // Everything a grounded system message adds around its evidence blocks
        // and profile.
        let frame = "\n\nSelected local evidence:\n\n\nRetrieval confidence: low — clearly state uncertainty\n\n\n\n"
        XCTAssertLessThanOrEqual(
            StreamingChatResponder.groundedInstruction.count
                + frame.count
                + StreamingChatResponder.citationReminder.count,
            budget.maximumInstructionCharacters
        )
        XCTAssertLessThanOrEqual(
            StreamingChatResponder.generalInstruction.count + 2,
            budget.maximumInstructionCharacters
        )

        let system = StreamingChatResponder.systemMessage(
            retrieval: Self.evidence(count: 9, excerptCharacters: 1_200).fitting(),
            systemProfile: Self.oversizedProfile
        )
        XCTAssertLessThanOrEqual(system.count, budget.maximumSystemCharacters)
        XCTAssertTrue(system.contains("Current local date and time:"), "Shortening the profile keeps the date.")
        XCTAssertEqual(system.components(separatedBy: "BEGIN SOURCE [").count - 1, 6)
    }

    func testGroundedSystemMessageEndsWithTheCitationRuleAndAGeneralOneHasNone() {
        let grounded = StreamingChatResponder.systemMessage(
            retrieval: Self.evidence(count: 2, excerptCharacters: 300),
            systemProfile: Self.oversizedProfile
        )
        let general = StreamingChatResponder.systemMessage(
            retrieval: .empty,
            systemProfile: Self.oversizedProfile
        )

        XCTAssertTrue(grounded.hasPrefix(StreamingChatResponder.groundedInstruction + "\n\nSelected local evidence:\nBEGIN SOURCE [S1] | "))
        XCTAssertTrue(grounded.contains("END SOURCE [S2]\n\nRetrieval confidence: low — clearly state uncertainty\n\nCurrent local date and time: "))
        XCTAssertTrue(grounded.hasSuffix("\n\n" + StreamingChatResponder.citationReminder))
        XCTAssertFalse(
            StreamingChatResponder.citationReminder.contains("[S"),
            "A sample citation in the last line is copied into answers verbatim."
        )
        XCTAssertTrue(general.hasPrefix(StreamingChatResponder.generalInstruction + "\n\nCurrent local date and time: "))
        XCTAssertFalse(general.contains("citation"))
        XCTAssertFalse(general.contains("Selected local evidence"))
    }

    // MARK: - History

    func testHistoryKeepsTheNewestWholeMessagesThatFit() {
        let history = [
            ChatMessage(role: .user, text: String(repeating: "a", count: 300)),
            ChatMessage(role: .assistant, text: String(repeating: "b", count: 300)),
            ChatMessage(role: .user, text: String(repeating: "c", count: 300)),
            ChatMessage(role: .assistant, text: String(repeating: "d", count: 300)),
        ]

        let bounded = budget.boundedHistory(history, characterBudget: 700)

        XCTAssertEqual(bounded.map(\.id), history.suffix(2).map(\.id))
        XCTAssertEqual(bounded.map(\.text), history.suffix(2).map(\.text))
        XCTAssertEqual(budget.boundedHistory(history, characterBudget: 1_200), history)
        XCTAssertTrue(budget.boundedHistory(history, characterBudget: 0).isEmpty)
    }

    func testHistoryCutsTheFirstMessageThatDoesNotFitAndDropsEverythingOlder() {
        let history = [
            ChatMessage(role: .user, text: "oldest question"),
            ChatMessage(role: .assistant, text: "Start of the answer. " + String(repeating: "x", count: 900)),
            ChatMessage(role: .user, text: String(repeating: "q", count: 100)),
        ]

        let bounded = budget.boundedHistory(history, characterBudget: 400)

        XCTAssertEqual(bounded.map(\.role), [.assistant, .user])
        XCTAssertEqual(bounded.first?.text.count, 300)
        XCTAssertEqual(bounded.first?.text.hasPrefix("Start of the answer."), true)
        XCTAssertEqual(bounded.last, history.last)
        XCTAssertEqual(bounded.reduce(0) { $0 + $1.text.count }, 400)
    }

    func testHistoryDropsAMessageInsteadOfKeepingAUselessFragment() {
        let history = [
            ChatMessage(role: .assistant, text: String(repeating: "x", count: 900)),
            ChatMessage(role: .user, text: String(repeating: "q", count: 100)),
        ]

        let bounded = budget.boundedHistory(history, characterBudget: 250)

        XCTAssertEqual(bounded, [history[1]], "150 characters of an answer are less than `minimumTruncatedCharacters`.")
    }

    func testHistoryIsBoundedByCharactersByDefaultAndStillByMessageCount() {
        let long = (0..<8).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant, text: String(repeating: "h", count: 5_000))
        }
        let short = (0..<12).map { ChatMessage(role: .user, text: "message \($0)") }

        XCTAssertLessThanOrEqual(
            budget.boundedHistory(long).reduce(0) { $0 + $1.text.count },
            budget.maximumHistoryCharacters
        )
        XCTAssertEqual(budget.boundedHistory(short).map(\.text), short.suffix(8).map(\.text))
    }

    // MARK: - Assembly

    func testMessagesFitThePromptWithEveryPartAtItsMaximum() {
        let system = String(repeating: "s", count: budget.maximumSystemCharacters)
        let history = (0..<8).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant, text: String(repeating: "h", count: 5_000))
        }
        let question = String(repeating: "q", count: budget.reservedQuestionCharacters)

        let messages = budget.messages(
            system: system,
            history: history,
            question: question,
            attachedContext: String(repeating: "c", count: 20_000)
        )

        XCTAssertEqual(Self.characters(in: messages), budget.promptCharacters)
        XCTAssertEqual(messages.first, .system(system))
        XCTAssertEqual(
            messages.last,
            .user("\(question)\n\n\(ChatRequest.attachedContextLabel)\n\(String(repeating: "c", count: 4_200))")
        )
        XCTAssertEqual(
            Self.characters(in: Array(messages.dropFirst().dropLast())),
            budget.minimumHistoryCharacters
        )
    }

    func testHistoryGetsItsFullShareWhenTheOtherPartsLeaveRoom() {
        let history = (0..<8).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant, text: String(repeating: "h", count: 1_000))
        }

        let messages = budget.messages(
            system: String(repeating: "s", count: 9_000),
            history: history,
            question: "When is the review?",
            attachedContext: ""
        )

        XCTAssertEqual(messages.last, .user("When is the review?"))
        XCTAssertEqual(
            Self.characters(in: Array(messages.dropFirst().dropLast())),
            budget.maximumHistoryCharacters
        )
        XCTAssertEqual(messages.dropFirst().first?.role, .user)
    }

    func testLongQuestionIsSentWholeAndTakesItsExtraFromTheHistory() {
        let system = String(repeating: "s", count: budget.maximumSystemCharacters)
        let question = String(repeating: "q", count: 6_000)
        let history = [ChatMessage(role: .assistant, text: String(repeating: "h", count: 5_000))]

        let messages = budget.messages(system: system, history: history, question: question, attachedContext: "")

        XCTAssertEqual(messages.last, .user(question))
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages[1].content.count, budget.promptCharacters - system.count - question.count)
        XCTAssertEqual(Self.characters(in: messages), budget.promptCharacters)
    }

    func testQuestionLongerThanTheWholePromptIsCutAndTheHistoryDropped() {
        let system = String(repeating: "s", count: 2_000)
        let history = [ChatMessage(role: .assistant, text: "An earlier answer.")]

        let messages = budget.messages(
            system: system,
            history: history,
            question: String(repeating: "q", count: 40_000),
            attachedContext: "clipboard"
        )

        XCTAssertEqual(messages.map(\.role), [.system, .user])
        XCTAssertEqual(Self.characters(in: messages), budget.promptCharacters)
        XCTAssertTrue(try XCTUnwrap(messages.last?.content).hasSuffix("\(ChatRequest.attachedContextLabel)\nclipboard"))
    }

    // MARK: - Evidence

    func testEvidenceWithinTheBudgetIsLeftAlone() {
        let result = Self.evidence(count: 6, excerptCharacters: 1_200)

        XCTAssertEqual(result.fitting(), result)
    }

    func testEvidenceBeyondTheBudgetIsCutInRankOrderKeepingCitationIDs() {
        // Six excerpts of 1,500 characters, as a repository without an index
        // returns them: four fit whole, the fifth keeps its beginning.
        let result = Self.evidence(count: 6, excerptCharacters: 1_500)

        let fitted = result.fitting()

        XCTAssertEqual(fitted.evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5"])
        XCTAssertEqual(fitted.evidence.map(\.excerpt.count), [1_500, 1_500, 1_500, 1_500, 1_200])
        XCTAssertEqual(fitted.evidence.prefix(4), result.evidence.prefix(4))
        XCTAssertEqual(fitted.evidence[4].chunkID, result.evidence[4].chunkID)
        XCTAssertEqual(fitted.evidence[4].endOffset, 1_200)
        XCTAssertEqual(fitted.evidence[4].metadata, result.evidence[4].metadata)
        XCTAssertEqual(fitted.rankedCandidates, result.rankedCandidates)
        XCTAssertEqual(fitted.isLowConfidence, result.isLowConfidence)
    }

    func testEvidenceIsLimitedToTheSlotsOfOnePromptAndDropsUselessFragments() {
        let many = Self.evidence(count: 9, excerptCharacters: 100)
        // 7,100 characters in five items leave 100 for the sixth.
        let tight = Self.evidence(count: 6, excerptCharacters: 1_420)

        XCTAssertEqual(many.fitting().evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5", "S6"])
        XCTAssertEqual(tight.fitting().evidence.count, 5)
        XCTAssertTrue(tight.fitting().evidence.allSatisfy { $0.excerpt.count == 1_420 })
    }

    // MARK: - End to end

    func testWorstCaseQuestionReachesTheModelWithinTheContextWindow() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-budget-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        let database = try NotchBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
        let repository = LocalSourceRepository(
            fileURL: directory.appendingPathComponent("local-sources.json"),
            database: database
        )
        try await repository.bootstrap()
        let notes = ConnectorRecord(
            kind: .appleNotes,
            displayName: "Notes",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        // Eight notes of exactly one full chunk each, with the longest
        // titles, references and metadata a connector could plausibly store.
        let texts = (1...8).map { index -> String in
            let opening = "Harbor ledger entry \(index) records the quarterly mooring fees. "
            let ending = " Entry \(index) closes with balance \(index)00."
            return opening
                + String(repeating: "w", count: 1_200 - opening.count - ending.count)
                + ending
        }
        _ = try await repository.commitSourceGeneration(record: notes, documents: texts.enumerated().map { index, text in
            ConnectorDocument(
                connectorID: notes.id,
                externalID: "x-coredata://" + String(repeating: "p", count: 300) + "/\(index)",
                title: "Harbor ledger \(index + 1) " + String(repeating: "t", count: 200),
                text: text,
                sourceLabel: "Notes",
                modifiedAt: Date(timeIntervalSince1970: 1_797_800_000),
                metadata: [
                    "sender": String(repeating: "f", count: 200),
                    "recipients": String(repeating: "r", count: 200),
                    "attendees": String(repeating: "a", count: 200),
                    "location": String(repeating: "l", count: 200),
                    "start": "2026-12-21T09:30:00Z",
                    "end": "2026-12-21T10:30:00Z",
                    "folder": String(repeating: "d", count: 200),
                ]
            )
        })
        let provider = BudgetProbeProvider()
        let traces = EvalTraceBox()
        let responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            systemProfileProvider: FixedProfileProvider(profile: Self.oversizedProfile),
            retrievalTrace: { traces.record($0) }
        )
        let conversation = (0..<10).map { index in
            ChatMessage(
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Earlier turn \(index). " + String(repeating: "h", count: 5_000)
            )
        }
        let question = "Search my notes for the harbor ledger entries and list each closing balance."

        for try await _ in responder.stream(ChatRequest(
            question: question,
            attachedContext: String(repeating: "c", count: 9_000),
            conversation: conversation
        )) {}

        let messages = provider.lastMessages
        let system = try XCTUnwrap(messages.first { $0.role == .system }?.content)
        let total = Self.characters(in: messages)
        XCTAssertLessThanOrEqual(total, budget.promptCharacters)
        XCTAssertLessThanOrEqual(system.count, budget.maximumSystemCharacters)
        XCTAssertLessThanOrEqual(
            budget.estimatedTokens(forCharacters: total) + budget.answerTokens + budget.headroomTokens,
            budget.contextWindowTokens
        )

        // Six whole chunks reach the model, and the trace lists exactly them.
        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5", "S6"])
        XCTAssertEqual(system.components(separatedBy: "BEGIN SOURCE [").count - 1, 6)
        XCTAssertEqual(texts.filter { system.contains($0) }.count, 6)
        for evidence in trace.evidence {
            let words = evidence.item.documentTitle.split(separator: " ")
            let index = try XCTUnwrap(words.count > 2 ? Int(words[2]) : nil)
            let text = try XCTUnwrap(texts.indices.contains(index - 1) ? texts[index - 1] : nil)
            let block = try XCTUnwrap(system.components(separatedBy: "BEGIN SOURCE [\(evidence.citationID)]").last)
            XCTAssertTrue(block.contains(text), "\(evidence.citationID) is the chunk the trace names.")
        }
        XCTAssertFalse(system.contains("[S7]"))

        // The question is whole, the attached context bounded, and the
        // history is what was left.
        let userTurn = try XCTUnwrap(messages.last)
        XCTAssertEqual(
            userTurn,
            .user("\(question)\n\n\(ChatRequest.attachedContextLabel)\n\(String(repeating: "c", count: 4_200))")
        )
        let history = messages.dropFirst().dropLast()
        XCTAssertFalse(history.isEmpty)
        XCTAssertGreaterThanOrEqual(Self.characters(in: Array(history)), budget.minimumHistoryCharacters)
        XCTAssertEqual(history.last?.content, conversation.last?.text.prefix(history.last?.content.count ?? 0).description)
    }

    func testEvidenceFromARepositoryWithoutAnIndexIsCutBeforeThePromptAndTheTrace() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchbrain-budget-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Without a database the repository returns the first 1,500 characters
        // of each matching document: 9,000 for six.
        let repository = LocalSourceRepository(fileURL: directory.appendingPathComponent("sources.json"))
        let folder = ConnectorRecord(
            kind: .folder,
            displayName: "Ledgers",
            configuration: .init(initialSyncCompleted: true),
            status: .ready,
            lastSuccessfulSync: .now
        )
        _ = try await repository.commitSourceGeneration(record: folder, documents: (1...6).map { index in
            ConnectorDocument(
                connectorID: folder.id,
                externalID: "ledger-\(index).md",
                title: "Ledger \(index)",
                text: "Harbor ledger volume \(index). " + String(repeating: "w", count: 2_000),
                sourceLabel: "Ledgers",
                metadata: ["path": "/tmp/ledger-\(index).md"]
            )
        })
        let provider = BudgetProbeProvider()
        let traces = EvalTraceBox()
        let responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            retrievalTrace: { traces.record($0) }
        )

        for try await _ in responder.stream(ChatRequest(question: "Search my folder for the harbor ledger volume")) {}

        let system = try XCTUnwrap(provider.lastMessages.first { $0.role == .system }?.content)
        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5"])
        XCTAssertEqual(system.components(separatedBy: "BEGIN SOURCE [").count - 1, 5)
        XCTAssertFalse(system.contains("[S6]"))
        XCTAssertLessThanOrEqual(system.count, budget.maximumSystemCharacters)
        let excerptCharacters = system
            .components(separatedBy: "CONTENT (the facts you must answer from)\n")
            .dropFirst()
            .map { $0.components(separatedBy: "\nEND SOURCE [")[0].count }
        XCTAssertEqual(excerptCharacters, [1_500, 1_500, 1_500, 1_500, 1_200])
        XCTAssertEqual(excerptCharacters.reduce(0, +), budget.maximumEvidenceCharacters)
    }

    // MARK: - Fixtures

    private static func characters(in messages: [InferenceChatMessage]) -> Int {
        messages.reduce(0) { $0 + $1.content.count }
    }

    private static func evidence(count: Int, excerptCharacters: Int) -> EvidenceSearchResult {
        let evidence = (1...count).map { index in
            RetrievalEvidence(
                citationID: "S\(index)",
                chunkID: UUID(),
                sourceTitle: "Record \(index) " + String(repeating: "t", count: 300),
                sourceType: SourceConnectorKind.appleMail.rawValue,
                sourcePath: "message://" + String(repeating: "p", count: 400),
                sourceDate: Date(timeIntervalSince1970: 1_797_800_000),
                excerpt: String(repeating: "e", count: excerptCharacters),
                startOffset: 0,
                endOffset: excerptCharacters,
                pageNumber: nil,
                score: 1 / Double(index),
                metadata: [
                    "sender": String(repeating: "f", count: 300),
                    "recipients": String(repeating: "r", count: 300),
                    "sentDate": "2026-12-18T09:14:00Z",
                    "mailbox": String(repeating: "m", count: 300),
                ]
            )
        }
        return EvidenceSearchResult(
            evidence: evidence,
            isLowConfidence: true,
            rankedCandidates: evidence.map {
                RetrievalTraceItem(
                    chunkID: $0.chunkID, documentID: UUID(), sourceID: UUID(),
                    connectorKind: $0.sourceType, documentTitle: $0.sourceTitle
                )
            }
        )
    }

    /// A profile whose device-supplied strings are far longer than any real Mac's.
    private static let oversizedProfile = SystemProfile(
        userDisplayName: String(repeating: "u", count: 600),
        computerName: String(repeating: "n", count: 600),
        hardwareModel: "Mac16,7",
        processor: String(repeating: "p", count: 600),
        memoryBytes: 24_000_000_000,
        operatingSystem: "macOS 26.0",
        totalDiskBytes: 1_000_000_000_000,
        availableDiskBytes: 512_000_000_000,
        localeIdentifier: "en_IN",
        timeZoneIdentifier: "Asia/Kolkata",
        currentDate: Date(timeIntervalSince1970: 1_797_800_000)
    )
}

private struct FixedProfileProvider: SystemProfileProviding {
    let profile: SystemProfile
    func currentProfile() -> SystemProfile { profile }
}

/// Answers with a cited sentence and records the messages it was sent.
private final class BudgetProbeProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var messages = [InferenceChatMessage]()

    var lastMessages: [InferenceChatMessage] { lock.withLock { messages } }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        lock.withLock { self.messages = messages }
        return AsyncThrowingStream { continuation in
            continuation.yield("The balances are listed. [S1]")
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
