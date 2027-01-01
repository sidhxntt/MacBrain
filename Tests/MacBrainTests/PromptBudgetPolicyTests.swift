import XCTest
@testable import MacBrain

final class PromptBudgetPolicyTests: XCTestCase {
    private let budget = PromptBudgetPolicy.standard
    private var directory: URL?

    override func tearDown() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    // MARK: - Arithmetic

    func testBudgetArithmeticInTokens() {
        XCTAssertEqual(budget.contextWindowTokens, 8_192)
        XCTAssertEqual(budget.answerTokens, 1_024)
        XCTAssertEqual(budget.promptTokens, 6_656)
        XCTAssertEqual(budget.maximumAttachedTurnTokens, 1_065)
        XCTAssertEqual(
            budget.minimumEvidenceTokens, 2_131,
            "Even with every other part at its maximum, two or three blocks fit."
        )
        XCTAssertEqual(
            budget.maximumInstructionTokens + budget.maximumProfileTokens + budget.maximumAttachedTurnTokens
                + budget.reservedQuestionTokens + 2 * budget.messageOverheadTokens
                + budget.maximumHistoryTokens + budget.minimumEvidenceTokens,
            budget.promptTokens
        )
        XCTAssertGreaterThanOrEqual(budget.minimumEvidenceTokens, budget.reservedEvidenceTokens)
        // The headroom covers an estimate 5% short of the real count.
        XCTAssertGreaterThanOrEqual(Double(budget.headroomTokens), Double(budget.promptTokens) * 0.05)
    }

    /// The worst case built from the densest text measured, not from the
    /// budget's own constants: digits and phone numbers in every evidence
    /// block, Devanagari history, an attached context of identifiers and a
    /// long question.
    func testWorstDensityPromptLeavesTheWholeAnswerAndHeadroom() throws {
        let numbers = String(repeating: "2026-12-21 | INV-48213 | 1250.00 | +91 9876543210\n", count: 30)
        let devanagari = String(repeating: "बॉयलर इंजीनियर मंगलवार सुबह आएगा। ", count: 60)
        let identifiers = (0..<200).map { _ in UUID().uuidString }.joined(separator: " ")
        let history = (0..<8).map { index in
            ChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant, text: devanagari)
        }
        let parts = Self.parts(
            evidence: Self.evidence(count: 6, excerpt: String(numbers.prefix(1_200))),
            history: history,
            question: String(repeating: "Which invoice 48213 line is due? ", count: 30),
            attachedContext: identifiers
        )

        let assembly = budget.assemble(parts)

        let estimate = budget.tokens(of: assembly.messages)
        XCTAssertEqual(estimate, assembly.estimatedTokens)
        XCTAssertLessThanOrEqual(estimate, budget.promptTokens)
        XCTAssertLessThanOrEqual(estimate + budget.answerTokens + budget.headroomTokens, budget.contextWindowTokens)
        // The model's count for text this dense is at most 5% above the
        // estimate (`PromptTokenEstimatorTests`); that still fits.
        XCTAssertLessThanOrEqual(Int(Double(estimate) * 1.05) + budget.answerTokens, budget.contextWindowTokens)

        // Whole blocks were dropped from the bottom of the ranking.
        XCTAssertLessThan(assembly.evidence.count, 6)
        XCTAssertGreaterThanOrEqual(assembly.evidence.count, 1)
        XCTAssertEqual(assembly.evidence, Array(parts.evidence.prefix(assembly.evidence.count)))
        let system = try XCTUnwrap(assembly.messages.first?.content)
        XCTAssertEqual(system.components(separatedBy: "BEGIN SOURCE [").count - 1, assembly.evidence.count)
        for item in assembly.evidence {
            XCTAssertTrue(system.contains(item.excerpt), "\(item.citationID) is sent whole.")
        }
        // The question is whole; the attached context says it was shortened.
        let userTurn = try XCTUnwrap(assembly.messages.last?.content)
        XCTAssertTrue(userTurn.hasPrefix(parts.question + "\n\n" + ChatRequest.attachedContextLabel))
        XCTAssertTrue(userTurn.hasSuffix(PromptBudgetPolicy.shortenedContextNote))
    }

    func testSixWholeBlocksOfOrdinaryTextFit() {
        let prose = String(repeating: "The boiler engineer will visit on Tuesday morning to check the valve. ", count: 20)
        let parts = Self.parts(
            evidence: Self.evidence(count: 6, excerpt: String(prose.prefix(1_200))),
            history: [],
            question: "When is the engineer coming?",
            attachedContext: ""
        )

        XCTAssertEqual(budget.assemble(parts).evidence.count, 6)
    }

    /// Evidence takes what the history and attached context leave: with
    /// neither, more blocks of dense text fit than beside a full history.
    func testDenseEvidenceUsesTheRoomHistoryLeaves() {
        let numbers = String(repeating: "2026-12-21 | INV-48213 | 1250.00 | +91 98765 43210\n", count: 30)
        let evidence = Self.evidence(count: 6, excerpt: String(numbers.prefix(1_200)))
        let alone = budget.assemble(Self.parts(evidence: evidence, history: [], question: "Which invoice is due?", attachedContext: ""))
        let withHistory = budget.assemble(Self.parts(
            evidence: evidence,
            history: Self.exchanges(4, questionTokens: 400, answerTokens: 400),
            question: "Which invoice is due?",
            attachedContext: ""
        ))

        XCTAssertTrue((4...5).contains(alone.evidence.count), "\(alone.evidence.count) blocks")
        XCTAssertLessThan(withHistory.evidence.count, alone.evidence.count)
        XCTAssertFalse(withHistory.history.isEmpty)
        for assembly in [alone, withHistory] {
            XCTAssertLessThanOrEqual(assembly.estimatedTokens, budget.promptTokens)
        }
    }

    func testBestBlockThatAloneDoesNotFitIsCutInsteadOfTheQuestion() throws {
        let question = String(repeating: "ab ", count: 4_600)
        let digits = String(repeating: "0123456789", count: 120)
        let assembly = budget.assemble(Self.parts(
            evidence: Self.evidence(count: 2, excerpt: digits),
            history: [],
            question: question,
            attachedContext: ""
        ))

        XCTAssertEqual(assembly.messages.last, .user(question), "The question is whole.")
        let only = try XCTUnwrap(assembly.evidence.first)
        XCTAssertEqual(assembly.evidence.count, 1)
        XCTAssertTrue(only.excerpt.hasSuffix(PromptBudgetPolicy.truncationMarker))
        XCTAssertTrue(digits.hasPrefix(only.excerpt.dropLast(PromptBudgetPolicy.truncationMarker.count)))
        XCTAssertTrue(try XCTUnwrap(assembly.messages.first?.content).contains(only.excerpt))
        XCTAssertLessThanOrEqual(assembly.estimatedTokens, budget.promptTokens)
    }

    func testModelOptionsUseTheBudgetedWindowAndAnswerLength() {
        XCTAssertEqual(OllamaChatOptions.macBrainDefaults.numContext, budget.contextWindowTokens)
        XCTAssertEqual(OllamaChatOptions.macBrainDefaults.numPredict, budget.answerTokens)
        XCTAssertEqual(RetrievalConfiguration().contextCharacterBudget, budget.maximumEvidenceCharacters)
        XCTAssertEqual(
            budget.maximumEvidenceCharacters,
            budget.maximumEvidenceItems * DocumentChunker().maximumUTF16Length,
            "Retrieval selects six whole chunks."
        )
    }

    func testInstructionsAndProfileStayWithinTheirShares() {
        // Everything a grounded system message adds around its evidence blocks
        // and profile.
        let frame = "\n\nSelected local evidence:\n\n\nRetrieval confidence: low — clearly state uncertainty\n\n\n\n"
            + StreamingChatResponder.hiddenSecretNote + "\n\n" + AnswerForm.date.instruction + "\n\n"
        XCTAssertLessThanOrEqual(
            budget.tokens(StreamingChatResponder.groundedInstruction + frame + StreamingChatResponder.citationReminder),
            budget.maximumInstructionTokens
        )
        XCTAssertLessThanOrEqual(
            budget.tokens(StreamingChatResponder.generalInstruction + "\n\n"),
            budget.maximumInstructionTokens
        )

        let general = StreamingChatResponder.systemMessage(retrieval: .empty, systemProfile: Self.oversizedProfile)
        let profile = general.dropFirst(StreamingChatResponder.generalInstruction.count + 2)
        XCTAssertLessThanOrEqual(budget.tokens(profile), budget.maximumProfileTokens)
        XCTAssertTrue(profile.hasPrefix("Current local date and time:"), "Shortening the profile keeps the date.")
    }

    func testGroundedSystemMessageEndsWithTheCitationRuleAndAGeneralOneHasNone() {
        let grounded = StreamingChatResponder.systemMessage(
            retrieval: Self.evidence(count: 2, excerpt: String(repeating: "e", count: 300)),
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

    /// "Say when it is not found" and "an uncited answer is discarded" must
    /// not pull against each other: the not-found token is the one reply
    /// both rules exempt, and a partial answer still cites.
    func testNotFoundAndCitationRulesNameTheSameSingleException() {
        let instruction = StreamingChatResponder.groundedInstruction
        let reminder = StreamingChatResponder.citationReminder
        let token = NotFoundSentinel.token

        XCTAssertTrue(instruction.contains("reply with exactly \(token) and nothing else"))
        XCTAssertTrue(instruction.contains("Every reply other than \(token) cites"))
        XCTAssertTrue(instruction.contains("including one that says what is missing"))
        XCTAssertTrue(reminder.contains("\(token), alone, is the only reply without one"))
        XCTAssertTrue(reminder.contains("discarded"))
        for phrase in ["could not find", "couldn't find", "say you cannot", "say that you"] {
            XCTAssertFalse(instruction.localizedCaseInsensitiveContains(phrase), phrase)
            XCTAssertFalse(reminder.localizedCaseInsensitiveContains(phrase), phrase)
        }
    }

    // MARK: - History

    func testHistoryKeepsTheNewestWholeExchangesThatFit() {
        let history = Self.exchanges(4, questionTokens: 100, answerTokens: 200)
        // Each exchange costs 300 tokens of text and 10 of template.
        let bounded = budget.boundedHistory(history, tokenBudget: 700)

        XCTAssertEqual(bounded, Array(history.suffix(4)))
        XCTAssertEqual(budget.boundedHistory(history, tokenBudget: 1_240), history)
        XCTAssertTrue(budget.boundedHistory(history, tokenBudget: 0).isEmpty)
    }

    func testHistoryKeepsTheQuestionWithAMarkedCutAnswerAndDropsEverythingOlder() throws {
        let history = Self.exchanges(3, questionTokens: 100, answerTokens: 400)

        // The newest exchange fits (510); 290 are left for the next one,
        // whose question takes 105 and answer gets the rest.
        let bounded = budget.boundedHistory(history, tokenBudget: 800)

        XCTAssertEqual(bounded.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertEqual(bounded[0], history[2])
        XCTAssertEqual(Array(bounded[2...]), Array(history[4...]))
        let cut = bounded[1]
        XCTAssertEqual(cut.id, history[3].id)
        XCTAssertTrue(cut.text.hasSuffix(PromptBudgetPolicy.truncationMarker))
        XCTAssertTrue(history[3].text.hasPrefix(cut.text.dropLast(PromptBudgetPolicy.truncationMarker.count)))
        XCTAssertLessThanOrEqual(
            bounded.reduce(0) { $0 + budget.tokens($1.text) + budget.messageOverheadTokens },
            800
        )
    }

    func testHistoryDropsAnExchangeInsteadOfKeepingAUselessFragment() {
        let history = Self.exchanges(2, questionTokens: 100, answerTokens: 400)

        // 510 for the newest leaves 130: the older question (105) would
        // leave its answer less than `minimumTruncatedTokens`.
        let bounded = budget.boundedHistory(history, tokenBudget: 640)

        XCTAssertEqual(bounded, Array(history.suffix(2)))
    }

    func testHistoryNeverKeepsAnAnswerWithoutItsQuestion() {
        let history = [
            ChatMessage(role: .user, text: "one"),
            ChatMessage(role: .assistant, text: "two"),
            ChatMessage(role: .user, text: "three"),
            ChatMessage(role: .assistant, text: "four"),
            ChatMessage(role: .user, text: "five"),
        ]

        XCTAssertEqual(
            PromptBudgetPolicy(maximumHistoryMessages: 4).boundedHistory(history).map(\.text),
            ["three", "four", "five"]
        )
    }

    func testHistoryIsBoundedByTokensByDefaultAndStillByMessageCount() {
        let long = Self.exchanges(4, questionTokens: 1_000, answerTokens: 1_000)
        let short = (0..<12).map { ChatMessage(role: .user, text: "message \($0)") }

        XCTAssertLessThanOrEqual(
            budget.boundedHistory(long).reduce(0) { $0 + budget.tokens($1.text) + budget.messageOverheadTokens },
            budget.maximumHistoryTokens
        )
        XCTAssertEqual(budget.boundedHistory(short).map(\.text), short.suffix(8).map(\.text))
    }

    // MARK: - Assembly

    func testHistoryGetsItsFullShareWhenTheOtherPartsLeaveRoom() {
        let history = Self.exchanges(4, questionTokens: 300, answerTokens: 300)
        let assembly = budget.assemble(Self.parts(
            evidence: Self.evidence(count: 2, excerpt: "Short excerpt."),
            history: history,
            question: "When is the review?",
            attachedContext: ""
        ))

        XCTAssertEqual(assembly.messages.last, .user("When is the review?"))
        XCTAssertEqual(assembly.history.map(\.id), history.suffix(4).map(\.id), "Two whole exchanges (1,220) fit 1,500; three do not.")
        XCTAssertEqual(assembly.evidence.count, 2)
    }

    func testLongQuestionIsSentWholeAndTakesItsExtraFromTheHistory() {
        let question = String(repeating: "ab ", count: 4_000)
        let assembly = budget.assemble(Self.parts(
            evidence: Self.evidence(count: 6, excerpt: String(repeating: "word ", count: 240)),
            history: Self.exchanges(4, questionTokens: 300, answerTokens: 300),
            question: question,
            attachedContext: ""
        ))

        XCTAssertEqual(assembly.messages.last, .user(question))
        XCTAssertLessThanOrEqual(assembly.estimatedTokens, budget.promptTokens)
        XCTAssertLessThan(assembly.history.count, 8)
    }

    func testQuestionLongerThanTheWholePromptIsCutAndMarked() throws {
        let assembly = budget.assemble(Self.parts(
            evidence: Self.evidence(count: 3, excerpt: "Short excerpt."),
            history: [ChatMessage(role: .user, text: "Earlier question.")],
            question: String(repeating: "7", count: 40_000),
            attachedContext: "clipboard"
        ))

        XCTAssertEqual(assembly.messages.map(\.role), [.system, .user])
        XCTAssertEqual(assembly.evidence.count, 1, "The best block always stays.")
        XCTAssertLessThanOrEqual(assembly.estimatedTokens, budget.promptTokens)
        let userTurn = try XCTUnwrap(assembly.messages.last?.content)
        XCTAssertTrue(userTurn.contains(PromptBudgetPolicy.truncationMarker + "\n\n" + ChatRequest.attachedContextLabel))
        XCTAssertTrue(userTurn.hasSuffix("\(ChatRequest.attachedContextLabel)\nclipboard"))
    }

    // MARK: - Retry after the model refuses the prompt

    func testShrinkingDropsTheLowestRankedBlocksFirstThenTheOldestHistory() {
        let parts = Self.parts(
            evidence: Self.evidence(count: 6, excerpt: String(repeating: "word ", count: 240)),
            history: Self.exchanges(2, questionTokens: 200, answerTokens: 200),
            question: "Which ledger?",
            attachedContext: ""
        )
        let assembly = budget.assemble(parts)
        XCTAssertEqual(assembly.evidence.count, 6)
        XCTAssertEqual(assembly.history.count, 4)

        let byAThird = budget.shrinking(assembly, parts: parts, reportedPromptTokens: nil)
        let byReport = budget.shrinking(assembly, parts: parts, reportedPromptTokens: 20_000)

        let smaller = byAThird
        XCTAssertNotNil(smaller)
        XCTAssertLessThan(smaller?.evidence.count ?? 6, 6)
        XCTAssertEqual(smaller?.evidence, Array(parts.evidence.prefix(smaller?.evidence.count ?? 0)))
        XCTAssertEqual(smaller?.history.count, 4, "History goes only once the evidence is down to its best block.")
        XCTAssertLessThanOrEqual(smaller?.estimatedTokens ?? .max, assembly.estimatedTokens * 2 / 3 + 10)

        XCTAssertEqual(byReport?.evidence.count, 1)
        XCTAssertLessThan(byReport?.history.count ?? 4, 4)
    }

    func testShrinkingGivesNothingWhenOnlyTheBestBlockAndQuestionAreLeft() {
        let parts = Self.parts(
            evidence: Self.evidence(count: 1, excerpt: "Short excerpt."),
            history: [],
            question: "Which ledger?",
            attachedContext: ""
        )

        XCTAssertNil(budget.shrinking(budget.assemble(parts), parts: parts, reportedPromptTokens: 9_000))
    }

    // MARK: - Evidence selected by retrieval

    func testEvidenceWithinTheBudgetIsLeftAlone() {
        let result = Self.evidence(count: 6, excerpt: String(repeating: "e", count: 1_200))

        XCTAssertEqual(result.fitting(), result)
    }

    func testEvidenceBeyondTheBudgetIsSkippedWholeInRankOrderKeepingCitationIDs() {
        // Excerpts of 1,500 characters, as a repository without an index
        // returns them, then a short one: four long ones fit whole, the fifth
        // and sixth do not and give way to the short seventh.
        var items = Self.evidence(count: 6, excerpt: String(repeating: "e", count: 1_500)).evidence
        items.append(Self.evidence(count: 7, excerpt: String(repeating: "s", count: 900)).evidence[6])
        let result = EvidenceSearchResult(evidence: items, isLowConfidence: true)

        let fitted = result.fitting()

        XCTAssertEqual(fitted.evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S7"])
        XCTAssertEqual(fitted.evidence.map(\.excerpt.count), [1_500, 1_500, 1_500, 1_500, 900])
        XCTAssertEqual(fitted.evidence, [items[0], items[1], items[2], items[3], items[6]], "Nothing is cut.")
        XCTAssertEqual(fitted.isLowConfidence, result.isLowConfidence)
    }

    func testEvidenceIsLimitedToTheSlotsOfOnePromptAndOnlyAnOversizedFirstExcerptIsCut() throws {
        let many = Self.evidence(count: 9, excerpt: String(repeating: "e", count: 100))
        let oversized = Self.evidence(count: 2, excerpt: String(repeating: "e", count: 9_000))

        XCTAssertEqual(many.fitting().evidence.map(\.citationID), ["S1", "S2", "S3", "S4", "S5", "S6"])
        let cut = try XCTUnwrap(oversized.fitting().evidence.first)
        XCTAssertEqual(oversized.fitting().evidence.count, 1)
        XCTAssertEqual(cut.excerpt.count, budget.maximumEvidenceCharacters)
        XCTAssertTrue(cut.excerpt.hasSuffix(PromptBudgetPolicy.truncationMarker))
    }

    // MARK: - End to end

    func testWorstCaseQuestionReachesTheModelWithinTheContextWindow() async throws {
        let (repository, texts) = try await makeLedgerRepository(
            // Eight notes of one full chunk each, mostly digits, with the
            // longest titles, references and metadata a connector could
            // plausibly store.
            text: { index in
                let opening = "Harbor ledger entry \(index) records the quarterly mooring fees. "
                let ending = " Entry \(index) closes with balance \(index)00."
                let digits = String(repeating: "0123456789", count: 120)
                return opening + digits.prefix(1_200 - opening.count - ending.count) + ending
            }
        )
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
                text: "Earlier turn \(index). " + String(repeating: "बॉयलर इंजीनियर ", count: 300)
            )
        }
        let question = "Search my notes for the harbor ledger entries and list each closing balance."

        for try await _ in responder.stream(ChatRequest(
            question: question,
            attachedContext: String(repeating: "4", count: 9_000),
            conversation: conversation
        )) {}

        let messages = try XCTUnwrap(provider.requests.last)
        let system = try XCTUnwrap(messages.first { $0.role == .system }?.content)
        let total = budget.tokens(of: messages)
        XCTAssertLessThanOrEqual(total, budget.promptTokens)
        XCTAssertLessThanOrEqual(total + budget.answerTokens + budget.headroomTokens, budget.contextWindowTokens)

        // Whole chunks reach the model, as many as fit, and the trace lists
        // exactly them.
        let trace = try XCTUnwrap(traces.last)
        let blockCount = system.components(separatedBy: "BEGIN SOURCE [").count - 1
        XCTAssertGreaterThanOrEqual(blockCount, 1)
        XCTAssertLessThan(blockCount, 6, "Six blocks of digits do not fit beside a full history.")
        XCTAssertEqual(trace.evidence.map(\.citationID), (1...blockCount).map { "S\($0)" })
        XCTAssertEqual(texts.filter { system.contains($0) }.count, blockCount)
        for evidence in trace.evidence {
            let words = evidence.item.documentTitle.split(separator: " ")
            let index = try XCTUnwrap(words.count > 2 ? Int(words[2]) : nil)
            let text = try XCTUnwrap(texts.indices.contains(index - 1) ? texts[index - 1] : nil)
            let block = try XCTUnwrap(system.components(separatedBy: "BEGIN SOURCE [\(evidence.citationID)]").last)
            XCTAssertTrue(block.contains(text), "\(evidence.citationID) is the chunk the trace names.")
        }
        XCTAssertFalse(system.contains("[S\(blockCount + 1)]"))

        // The question is whole and the attached context marked as shortened.
        let userTurn = try XCTUnwrap(messages.last?.content)
        XCTAssertTrue(userTurn.hasPrefix(question + "\n\n" + ChatRequest.attachedContextLabel + "\n4444"))
        XCTAssertTrue(userTurn.hasSuffix(PromptBudgetPolicy.shortenedContextNote))
    }

    func testRefusedPromptIsRetriedOnceWithLessEvidenceAndTheTraceNamesWhatWasSent() async throws {
        let (repository, _) = try await makeLedgerRepository(text: Self.proseLedger)
        let provider = BudgetProbeProvider(refusals: [
            .server(status: 400, message: "request (12000 tokens) exceeds the available context size (8192 tokens)"),
        ])
        let traces = EvalTraceBox()
        let responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            systemProfileProvider: FixedProfileProvider(profile: Self.oversizedProfile),
            retrievalTrace: { traces.record($0) }
        )

        var answer = ""
        for try await token in responder.stream(ChatRequest(
            question: "Search my notes for the harbor ledger entries and list each closing balance."
        )) { answer += token }

        let requests = provider.requests
        XCTAssertEqual(requests.count, 2)
        let blocks = requests.map { request in
            (request.first?.content ?? "").components(separatedBy: "BEGIN SOURCE [").count - 1
        }
        XCTAssertEqual(blocks[0], 6)
        XCTAssertLessThan(blocks[1], blocks[0])
        XCTAssertGreaterThanOrEqual(blocks[1], 1)
        XCTAssertLessThan(budget.tokens(of: requests[1]), budget.tokens(of: requests[0]))
        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.terminal, "ready")
        XCTAssertEqual(trace.evidence.map(\.citationID), (1...blocks[1]).map { "S\($0)" })
        XCTAssertTrue(answer.hasPrefix("The ledger records the quarterly mooring fees. [S1]"))
    }

    func testSecondRefusalFailsTheRequestInsteadOfRetryingAgain() async throws {
        let (repository, _) = try await makeLedgerRepository(text: Self.proseLedger)
        let refusal = OllamaClientError.server(
            status: 400,
            message: "the prompt is longer than the context length currently available to the model"
        )
        let provider = BudgetProbeProvider(refusals: [refusal, refusal, refusal])
        let traces = EvalTraceBox()
        let responder = StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            systemProfileProvider: FixedProfileProvider(profile: Self.oversizedProfile),
            retrievalTrace: { traces.record($0) }
        )

        do {
            for try await _ in responder.stream(ChatRequest(
                question: "Search my notes for the harbor ledger entries and list each closing balance."
            )) {}
            XCTFail("A prompt the model refuses twice fails.")
        } catch let error as OllamaClientError {
            XCTAssertTrue(error.isContextOverflow)
        }

        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(traces.last?.terminal, "failed")
    }

    func testAnswerCutByTheWindowIsAskedAgainWithASmallerPrompt() async throws {
        let (repository, _) = try await makeLedgerRepository(text: Self.proseLedger)
        let provider = BudgetProbeProvider(completions: [
            ChatCompletion(doneReason: "length", promptTokens: 7_700, answerTokens: 492),
        ])
        let traces = EvalTraceBox()
        let responder = Self.responder(provider, repository, traces)

        let answer = try await Self.answer(responder)

        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertLessThan(budget.tokens(of: provider.requests[1]), budget.tokens(of: provider.requests[0]))
        XCTAssertFalse(answer.contains(StreamingChatResponder.cutAnswerNote))
        let blocks = (provider.requests[1].first?.content ?? "").components(separatedBy: "BEGIN SOURCE [").count - 1
        XCTAssertEqual(traces.last?.evidence.count, blocks, "The trace names what the answered request carried.")
    }

    func testAnswerStillCutAfterTheRetryIsShownMarked() async throws {
        let (repository, _) = try await makeLedgerRepository(text: Self.proseLedger)
        let cut = ChatCompletion(doneReason: "length", promptTokens: 7_700, answerTokens: 492)
        let provider = BudgetProbeProvider(completions: [cut, cut])
        let responder = Self.responder(provider, repository, EvalTraceBox())

        let answer = try await Self.answer(responder)

        XCTAssertEqual(provider.requests.count, 2, "One retry, not more.")
        XCTAssertTrue(answer.hasPrefix("The ledger records the quarterly mooring fees. [S1]" + StreamingChatResponder.cutAnswerNote))
        XCTAssertEqual(ChatCitationCard.parse(from: answer).map(\.citationID), ["S1"])
    }

    func testAnswerThatReachedItsOwnLengthLimitIsMarkedWithoutARetry() async throws {
        let (repository, _) = try await makeLedgerRepository(text: Self.proseLedger)
        let provider = BudgetProbeProvider(completions: [
            ChatCompletion(doneReason: "length", promptTokens: 3_100, answerTokens: 1_024),
        ])
        let responder = Self.responder(provider, repository, EvalTraceBox())

        let answer = try await Self.answer(responder)

        XCTAssertEqual(provider.requests.count, 1, "A smaller prompt would not make room for a longer answer.")
        XCTAssertTrue(answer.contains(StreamingChatResponder.cutAnswerNote))
    }

    func testEvidenceFromARepositoryWithoutAnIndexIsCutBeforeThePromptAndTheTrace() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-budget-" + UUID().uuidString, isDirectory: true)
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
                text: "Harbor ledger volume \(index). " + String(repeating: "word ", count: 400),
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
            systemProfileProvider: FixedProfileProvider(profile: Self.oversizedProfile),
            retrievalTrace: { traces.record($0) }
        )

        for try await _ in responder.stream(ChatRequest(question: "Search my folder for the harbor ledger volume")) {}

        let system = try XCTUnwrap(provider.requests.last?.first { $0.role == .system }?.content)
        let trace = try XCTUnwrap(traces.last)
        XCTAssertEqual(trace.evidence.map(\.citationID), ["S1", "S2", "S3", "S4"])
        XCTAssertEqual(system.components(separatedBy: "BEGIN SOURCE [").count - 1, 4)
        XCTAssertFalse(system.contains("[S5]"))
        let excerpts = system
            .components(separatedBy: "\nCONTENT\n")
            .dropFirst()
            .map { $0.components(separatedBy: "\nEND SOURCE [")[0] }
        XCTAssertEqual(excerpts.count, 4)
        // The budget cut none of them mid-text. Each long file excerpt is
        // then shown cut around the question's words, and marked
        // (`EvidencePresentation`).
        for excerpt in excerpts {
            XCTAssertFalse(excerpt.contains(PromptBudgetPolicy.truncationMarker), "Not cut by the budget.")
            XCTAssertTrue(excerpt.hasPrefix("Harbor ledger volume "))
            XCTAssertTrue(excerpt.hasSuffix(EvidencePresentation.trailingCutMarker))
            XCTAssertLessThanOrEqual(
                excerpt.count,
                EvidencePresentation.bulkWindowCharacters + EvidencePresentation.boundarySearchCharacters
                    + EvidencePresentation.trailingCutMarker.count
            )
        }
    }

    // MARK: - Fixtures

    private static func responder(
        _ provider: BudgetProbeProvider,
        _ repository: LocalSourceRepository,
        _ traces: EvalTraceBox
    ) -> StreamingChatResponder {
        StreamingChatResponder(
            provider: provider,
            repository: repository,
            selectedModel: { "qwen3:8b" },
            fallback: LocalMockChatResponder(),
            systemProfileProvider: FixedProfileProvider(profile: oversizedProfile),
            retrievalTrace: { traces.record($0) }
        )
    }

    private static func answer(_ responder: StreamingChatResponder) async throws -> String {
        var answer = ""
        for try await token in responder.stream(ChatRequest(
            question: "Search my notes for the harbor ledger entries and list each closing balance."
        )) { answer += token }
        return answer
    }

    private static func proseLedger(_ index: Int) -> String {
        let opening = "Harbor ledger entry \(index) records the quarterly mooring fees. "
        let ending = " Entry \(index) closes with balance \(index)00."
        let words = String(repeating: "word ", count: 240)
        return opening + words.prefix(1_200 - opening.count - ending.count) + ending
    }

    private func makeLedgerRepository(
        text: (Int) -> String
    ) async throws -> (LocalSourceRepository, [String]) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("macbrain-budget-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        let database = try MacBrainDatabase(url: directory.appendingPathComponent("macbrain.sqlite"))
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
        let texts = (1...8).map(text)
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
        return (repository, texts)
    }

    private static func parts(
        evidence: EvidenceSearchResult,
        history: [ChatMessage],
        question: String,
        attachedContext: String
    ) -> PromptParts {
        StreamingChatResponder.promptParts(
            request: ChatRequest(question: question, attachedContext: attachedContext, conversation: history),
            retrieval: evidence,
            systemProfile: oversizedProfile,
            // A follow-up to every exchange, so that only the budget cuts.
            followUp: FollowUpContext(
                earlierQuestions: [], retrievalQuery: question, citedChunkIDs: [],
                questionIDs: Set(history.map(\.id))
            )
        )
    }

    /// `count` question-and-answer exchanges whose texts are estimated at
    /// exactly the given number of tokens.
    private static func exchanges(_ count: Int, questionTokens: Int, answerTokens: Int) -> [ChatMessage] {
        (0..<count).flatMap { _ in
            [
                ChatMessage(role: .user, text: String(repeating: "ab ", count: questionTokens)),
                ChatMessage(role: .assistant, text: String(repeating: "ef ", count: answerTokens)),
            ]
        }
    }

    private static func evidence(count: Int, excerpt: String) -> EvidenceSearchResult {
        let evidence = (1...count).map { index in
            RetrievalEvidence(
                citationID: "S\(index)",
                chunkID: UUID(),
                sourceTitle: "Record \(index)",
                sourceType: SourceConnectorKind.appleMail.rawValue,
                sourcePath: "message://record-\(index)",
                sourceDate: Date(timeIntervalSince1970: 1_797_800_000),
                excerpt: excerpt,
                startOffset: 0,
                endOffset: excerpt.utf16.count,
                pageNumber: nil,
                score: 1 / Double(index),
                metadata: [
                    "sender": "Dana Park",
                    "sentDate": "2026-12-18T09:14:00Z",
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

/// Records the messages of every request. Refuses the first requests with
/// `refusals`, then answers with a cited sentence, ending each answer as the
/// next of `completions` says (a normal stop when they run out).
private final class BudgetProbeProvider: InferenceProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = [[InferenceChatMessage]]()
    private var refusals: [OllamaClientError]
    private var completions: [ChatCompletion]

    init(refusals: [OllamaClientError] = [], completions: [ChatCompletion] = []) {
        self.refusals = refusals
        self.completions = completions
    }

    var requests: [[InferenceChatMessage]] { lock.withLock { recorded } }

    func status() async -> InferenceProviderStatus {
        .ready(models: [.init(name: "qwen3:8b", size: nil, parameterSize: "8B", quantization: "Q4_K_M")])
    }

    func streamChat(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: OllamaClientError.malformedResponse) }
    }

    func streamChatEvents(model: String, messages: [InferenceChatMessage]) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let (refusal, completion) = lock.withLock { () -> (OllamaClientError?, ChatCompletion) in
            recorded.append(messages)
            if !refusals.isEmpty { return (refusals.removeFirst(), .unknown) }
            let completion = completions.isEmpty
                ? ChatCompletion(doneReason: "stop", promptTokens: 3_000, answerTokens: 12)
                : completions.removeFirst()
            return (nil, completion)
        }
        return AsyncThrowingStream { continuation in
            if let refusal {
                continuation.finish(throwing: refusal)
                return
            }
            continuation.yield(.token("The ledger records the quarterly mooring fees. [S1]"))
            continuation.yield(.finished(completion))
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
