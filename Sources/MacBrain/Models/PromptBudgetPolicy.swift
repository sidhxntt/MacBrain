import Foundation

/// Every size that decides whether a chat prompt fits the model's context
/// window, in one place.
///
/// Sizes are in tokens as `PromptTokenEstimator` estimates them, never in
/// characters: the same 1,200 characters are about 200 tokens of English and
/// about 1,100 of digits or Devanagari. The arithmetic:
///
///     context window (`num_ctx`)                          8,192 tokens
///     − answer (`num_predict`)                            1,024
///     − headroom                                            512
///     = prompt                                            6,656 tokens
///
///     instructions, evidence frame and citation reminder ≤ maximumInstructionTokens
///     date and Mac profile                                ≤ maximumProfileTokens
///     attached context with its label and note            ≤ maximumAttachedTurnTokens
///     question                                              reservedQuestionTokens
///     template, system and user messages                  2 × messageOverheadTokens
///     history                                             ≤ maximumHistoryTokens
///     ---------------------------------------------------------
///     evidence blocks: everything left, in the worst case ≥ minimumEvidenceTokens
///
/// (`testBudgetArithmeticInTokens` holds the figures.) Evidence takes what
/// the other parts leave, so a question with no history or attached context
/// gets several more blocks. Blocks are dropped whole, lowest ranked first;
/// only a best block that alone does not fit is cut, and marked. The history
/// may not take the evidence below `reservedEvidenceTokens`, and a long
/// question below `minimumEvidenceFloorTokens`. `assemble` enforces the
/// total, so an assembled prompt never exceeds `promptTokens` whatever its
/// parts are.
///
/// The headroom covers the 5% the estimate can fall short of the real count
/// (about 330 tokens of 6,656). Should the model still find the prompt too
/// long, the request fails instead of being cut (`truncate` and `shift` are
/// off), and `shrinking` gives the one smaller prompt the responder retries
/// with.
struct PromptBudgetPolicy: Sendable {
    static let standard = PromptBudgetPolicy()

    /// Marks text that was cut to fit, so neither the model nor a reader
    /// takes the cut for the end.
    static let truncationMarker = " …[truncated]"
    /// Ends attached context that was cut to fit.
    static let shortenedContextNote =
        "\n[The attached context was shortened to fit; the rest was not sent.]"

    /// `num_ctx` sent to Ollama.
    let contextWindowTokens = 8_192
    /// `num_predict` sent to Ollama: the longest answer.
    let answerTokens = 1_024
    /// Tokens kept free for the estimate's error.
    let headroomTokens = 512
    /// Chat-template tokens around each message (role markers).
    let messageOverheadTokens = 5

    /// The grounded or general instructions with everything around the
    /// evidence blocks and profile, the note on a hidden secret and the form of
    /// the answer included.
    let maximumInstructionTokens = 1_050
    /// `SystemProfile.promptContext`: current date and Mac profile.
    let maximumProfileTokens = 600
    /// Evidence blocks in one prompt.
    let maximumEvidenceItems = 6
    /// Evidence text one retrieval selects: `maximumEvidenceItems` whole
    /// chunks of `DocumentChunker`'s 1,200-character limit. The prompt then
    /// keeps as many of them as the token budget leaves room for.
    let maximumEvidenceCharacters = 7_200
    /// Evidence tokens the history may not take.
    let reservedEvidenceTokens = 2_000
    /// Evidence tokens a long question may not take: the question is cut
    /// instead.
    let minimumEvidenceFloorTokens = 400
    /// Everything in one evidence block except its text: citation ID, title,
    /// source type, dates, reference and block labels.
    let maximumEvidenceBlockOverheadCharacters = 600
    /// Question length the worst case is computed with. A longer question is
    /// sent whole and takes the difference from the history.
    let reservedQuestionTokens = 300
    /// A message that must be cut is dropped instead when less than this much
    /// of it would remain.
    let minimumTruncatedTokens = 50

    /// Context the user attached to the message (clipboard, selected text, …).
    let maximumContextTokens: Int
    let maximumHistoryMessages: Int
    let maximumHistoryTokens: Int

    init(
        maximumContextTokens: Int = 1_000,
        maximumHistoryMessages: Int = 8,
        maximumHistoryTokens: Int = 1_500
    ) {
        self.maximumContextTokens = maximumContextTokens
        self.maximumHistoryMessages = maximumHistoryMessages
        self.maximumHistoryTokens = maximumHistoryTokens
    }

    /// Tokens the whole prompt may use: system message, history and the
    /// user's turn together, template included.
    var promptTokens: Int { contextWindowTokens - answerTokens - headroomTokens }

    /// The largest attached context as it reaches the user's turn: the
    /// context, its label, the shortening note and the lines between them.
    var maximumAttachedTurnTokens: Int {
        maximumContextTokens
            + tokens(ChatRequest.attachedContextLabel)
            + tokens(Self.shortenedContextNote)
            + 3
    }

    /// Evidence tokens left when every other part is at its maximum and the
    /// question is within its reserve.
    var minimumEvidenceTokens: Int {
        promptTokens
            - maximumInstructionTokens
            - maximumProfileTokens
            - maximumAttachedTurnTokens
            - reservedQuestionTokens
            - 2 * messageOverheadTokens
            - maximumHistoryTokens
    }

    func tokens(_ text: some StringProtocol) -> Int {
        PromptTokenEstimator.tokens(in: text)
    }

    /// Tokens `messages` cost the model, template included.
    func tokens(of messages: [InferenceChatMessage]) -> Int {
        messages.reduce(0) { $0 + tokens($1.content) + messageOverheadTokens }
    }

    /// `text` cut to `maximum` tokens. A cut text ends with
    /// `truncationMarker`; nothing is returned when less than
    /// `minimumTruncatedTokens` of it would remain.
    func cut(_ text: String, toTokens maximum: Int) -> String {
        guard tokens(text) > maximum else { return text }
        let room = maximum - tokens(Self.truncationMarker)
        guard room >= minimumTruncatedTokens else { return "" }
        return PromptTokenEstimator.prefix(of: text, maximumTokens: room) + Self.truncationMarker
    }

    /// Attached context within `maximumContextTokens`. Context that had to be
    /// cut ends with `shortenedContextNote`, so the model knows it is partial.
    func boundedContext(_ context: String) -> String {
        guard tokens(context) > maximumContextTokens else { return context }
        return PromptTokenEstimator.prefix(of: context, maximumTokens: maximumContextTokens)
            + Self.shortenedContextNote
    }

    func boundedContext(_ attachments: [ContextAttachment]) -> String {
        boundedContext(attachments.map(\.promptLine).joined(separator: "\n"))
    }

    /// The most recent history that fits `tokenBudget`, oldest first.
    ///
    /// History is kept by exchange, a question with the answers that follow
    /// it, so an answer never reaches the model without the question it
    /// replied to. Exchanges are kept whole from the newest backwards, at
    /// most `maximumHistoryMessages` messages in all. In the first exchange
    /// that does not fit, the question is kept whole and its answer cut and
    /// marked with `truncationMarker` when enough of the answer would remain;
    /// otherwise that exchange is dropped. Everything older is dropped.
    ///
    /// - Parameter tokenBudget: `nil` uses `maximumHistoryTokens`.
    func boundedHistory(
        _ history: [ChatMessage],
        tokenBudget: Int? = nil
    ) -> [ChatMessage] {
        var remaining = max(0, tokenBudget ?? maximumHistoryTokens)
        var messageCount = 0
        var kept = [[ChatMessage]]()
        for exchange in Self.exchanges(in: history).reversed() {
            guard messageCount + exchange.count <= maximumHistoryMessages else { break }
            let cost = cost(of: exchange)
            if cost <= remaining {
                kept.append(exchange)
                remaining -= cost
                messageCount += exchange.count
                continue
            }
            if let partial = partialExchange(exchange, tokenBudget: remaining) {
                kept.append(partial)
            }
            break
        }
        return kept.reversed().flatMap { $0 }
    }

    /// `history` split into exchanges: each user message with the assistant
    /// messages after it. Assistant messages before the first user message
    /// form an exchange of their own.
    static func exchanges(in history: [ChatMessage]) -> [[ChatMessage]] {
        history.reduce(into: [[ChatMessage]]()) { exchanges, message in
            if message.role == .user || exchanges.isEmpty {
                exchanges.append([message])
            } else {
                exchanges[exchanges.count - 1].append(message)
            }
        }
    }

    private func cost(of messages: [ChatMessage]) -> Int {
        messages.reduce(0) { $0 + tokens($1.text) + messageOverheadTokens }
    }

    /// The beginning of `exchange` that fits `tokenBudget`: its question whole
    /// and its first answer cut, or `nil` when that leaves too little.
    private func partialExchange(_ exchange: [ChatMessage], tokenBudget: Int) -> [ChatMessage]? {
        guard let first = exchange.first else { return nil }
        guard first.role == .user, exchange.count > 1 else {
            // A lone message: keep its beginning.
            let text = cut(first.text, toTokens: tokenBudget - messageOverheadTokens)
            return text.isEmpty ? nil : [first.replacingText(with: text)]
        }
        let answer = cut(
            exchange[1].text,
            toTokens: tokenBudget - cost(of: [first]) - messageOverheadTokens
        )
        guard !answer.isEmpty else { return nil }
        return [first, exchange[1].replacingText(with: answer)]
    }

    /// The chat messages of one turn, fitted to `promptTokens`, with the
    /// evidence and history they carry.
    ///
    /// Order of precedence: the system message's instructions and profile;
    /// the attached context, up to `maximumContextTokens`; the question, whole
    /// unless the system message, the attached context and
    /// `minimumEvidenceFloorTokens` of evidence leave less; the history, up to
    /// `maximumHistoryTokens` and leaving the evidence
    /// `reservedEvidenceTokens`; the evidence, whole blocks in rank order with
    /// everything that is left, lowest ranked dropped first. A best block
    /// that alone does not fit has its excerpt cut and marked.
    func assemble(_ parts: PromptParts) -> PromptAssembly {
        let attached = boundedContext(parts.attachedContext)
        let attachedCost = attached.isEmpty
            ? 0
            : tokens(ChatRequest(question: "", attachedContext: attached).modelPrompt)
        var evidence = Array(parts.evidence.prefix(maximumEvidenceItems))
        // Each block also costs the blank line that joins it to the next.
        let blockCosts = evidence.map { tokens(parts.evidenceBlock($0)) + 2 }
        let frameCost = evidence.first.map { best in
            tokens(parts.systemMessage([best])) - tokens(parts.evidenceBlock(best))
        } ?? tokens(parts.systemMessage([]))

        let questionBudget = promptTokens
            - frameCost
            - attachedCost
            - 2 * messageOverheadTokens
            - min(blockCosts.first ?? 0, minimumEvidenceFloorTokens)
        let userTurn = ChatRequest(
            question: cut(parts.question, toTokens: max(0, questionBudget)),
            attachedContext: attached
        ).modelPrompt
        let userCost = tokens(userTurn) + messageOverheadTokens

        let history = boundedHistory(
            parts.history,
            tokenBudget: min(
                maximumHistoryTokens,
                promptTokens - frameCost - messageOverheadTokens - userCost
                    - min(blockCosts.reduce(0, +), reservedEvidenceTokens)
            )
        )
        let othersCost = cost(of: history) + userCost + messageOverheadTokens

        // Evidence takes the rest; lowest-ranked blocks are dropped whole.
        var system = parts.systemMessage(evidence)
        while evidence.count > 1, tokens(system) + othersCost > promptTokens {
            evidence.removeLast()
            system = parts.systemMessage(evidence)
        }
        if let best = evidence.first, evidence.count == 1, tokens(system) + othersCost > promptTokens {
            var room = tokens(best.excerpt) - (tokens(system) + othersCost - promptTokens)
            repeat {
                let excerpt = PromptTokenEstimator.prefix(
                    of: best.excerpt,
                    maximumTokens: max(0, room - tokens(Self.truncationMarker))
                ) + Self.truncationMarker
                evidence = [best.replacingExcerpt(with: excerpt)]
                system = parts.systemMessage(evidence)
                room -= 5
            } while tokens(system) + othersCost > promptTokens && room > 0
        }

        let messages = [InferenceChatMessage.system(system)]
            + history.map { message in
                InferenceChatMessage(
                    role: message.role == .user ? .user : .assistant,
                    content: message.text
                )
            }
            + [.user(userTurn)]
        return PromptAssembly(
            messages: messages,
            evidence: evidence,
            history: history,
            estimatedTokens: tokens(of: messages)
        )
    }

    /// A smaller prompt to retry with after the model reported `assembly` too
    /// long for its context window, or `nil` when nothing can be dropped.
    ///
    /// It drops the lowest-ranked evidence blocks first, always keeping the
    /// best one, then the oldest history exchanges, until the estimate has
    /// fallen by the share the model's own count says the prompt was over
    /// (`reportedPromptTokens`, when the error gives it), and by at least a
    /// third.
    func shrinking(
        _ assembly: PromptAssembly,
        parts: PromptParts,
        reportedPromptTokens: Int?
    ) -> PromptAssembly? {
        let estimated = assembly.estimatedTokens
        let overShare = reportedPromptTokens.map { reported in
            reported > promptTokens ? 1 - Double(promptTokens) / Double(reported) : 0
        } ?? 0
        let target = max(Int((Double(estimated) * overShare).rounded(.up)), estimated / 3)

        var removed = 0
        var evidence = assembly.evidence
        while removed < target, evidence.count > 1 {
            removed += tokens(parts.evidenceBlock(evidence.removeLast()))
        }
        var exchanges = Self.exchanges(in: assembly.history)
        while removed < target, !exchanges.isEmpty {
            removed += cost(of: exchanges.removeFirst())
        }
        let history = exchanges.flatMap { $0 }
        guard evidence.count < assembly.evidence.count || history.count < assembly.history.count else {
            return nil
        }
        return assemble(parts.replacing(evidence: evidence, history: history))
    }
}

/// What one chat turn is made of, before it is fitted to the context window.
struct PromptParts: Sendable {
    /// Retrieved evidence, best first.
    let evidence: [RetrievalEvidence]
    /// Earlier messages that may reach the model, oldest first.
    let history: [ChatMessage]
    let question: String
    let attachedContext: String
    /// The system message carrying the given evidence.
    let systemMessage: @Sendable ([RetrievalEvidence]) -> String
    /// One evidence block as the system message renders it.
    let evidenceBlock: @Sendable (RetrievalEvidence) -> String

    func replacing(evidence: [RetrievalEvidence], history: [ChatMessage]) -> PromptParts {
        PromptParts(
            evidence: evidence,
            history: history,
            question: question,
            attachedContext: attachedContext,
            systemMessage: systemMessage,
            evidenceBlock: evidenceBlock
        )
    }
}

/// A prompt fitted to the context window.
struct PromptAssembly: Sendable, Equatable {
    let messages: [InferenceChatMessage]
    /// The evidence the system message carries: exactly what the model sees.
    let evidence: [RetrievalEvidence]
    /// The history the messages carry, as sent (a cut answer is marked).
    let history: [ChatMessage]
    let estimatedTokens: Int
}

extension ChatMessage {
    /// The same message, keeping its identity and grounding, with other text.
    func replacingText(with text: String) -> ChatMessage {
        ChatMessage(
            id: id,
            role: role,
            text: text,
            createdAt: createdAt,
            groundingSourceIDs: groundingSourceIDs,
            groundingChunkIDs: groundingChunkIDs,
            usedSourceIDs: usedSourceIDs
        )
    }
}
