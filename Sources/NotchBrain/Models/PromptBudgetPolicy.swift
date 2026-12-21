import Foundation

/// Every size that decides whether a chat prompt fits the model's context
/// window, in one place.
///
/// Token counts are estimated from characters at `charactersPerToken`. The
/// arithmetic, with every part at its maximum:
///
///     context window (`num_ctx`)                        8,192 tokens
///     − answer (`num_predict`)                          1,024
///     − headroom                                        1,024
///     = prompt                                          6,144 tokens
///                                                     ≈ 21,504 characters
///
///     instructions                                    ≤  1,800 characters
///     date and Mac profile                            ≤  1,200
///     evidence, 6 blocks × (1,200 text + 600 header)  ≤ 10,800
///     attached context and its label                  ≤  4,292
///     question                                           1,000 reserved
///     ---------------------------------------------------------
///     left for the history in the worst case          ≥  2,412
///
/// The history normally gets `maximumHistoryCharacters`; it shrinks only when
/// the other parts leave less, and a question longer than its reserve takes
/// the difference from the history. `messages` enforces the total, so a prompt
/// never exceeds `promptCharacters` whatever its parts are.
///
/// The headroom covers the chat template's own tokens and estimate error: text
/// as dense as 3.0 characters per token still leaves the whole answer.
struct PromptBudgetPolicy: Sendable {
    static let standard = PromptBudgetPolicy()

    /// `num_ctx` sent to Ollama.
    let contextWindowTokens = 8_192
    /// `num_predict` sent to Ollama: the longest answer.
    let answerTokens = 1_024
    /// Tokens kept free for the chat template and estimate error.
    let headroomTokens = 1_024
    /// Estimated characters per token.
    let charactersPerToken = 3.5

    /// The system instructions without evidence or profile.
    let maximumInstructionCharacters = 1_800
    /// `SystemProfile.promptContext`: current date and Mac profile.
    let maximumProfileCharacters = 1_200
    /// Evidence blocks in one prompt.
    let maximumEvidenceItems = 6
    /// Evidence text in one prompt: `maximumEvidenceItems` whole chunks of
    /// `DocumentChunker`'s 1,200-character limit.
    let maximumEvidenceCharacters = 7_200
    /// Everything in one evidence block except its text: citation ID, title,
    /// source type, dates, reference and block labels.
    let maximumEvidenceBlockOverheadCharacters = 600
    /// Question length the worst case is computed with. Longer questions are
    /// sent whole and take the difference from the history.
    let reservedQuestionCharacters = 1_000
    /// A message or excerpt that must be cut is dropped instead when less than
    /// this much of it would remain.
    let minimumTruncatedCharacters = 200

    /// Context the user attached to the message (clipboard, selected text, …).
    let maximumContextCharacters: Int
    let maximumHistoryMessages: Int
    let maximumHistoryCharacters: Int

    init(
        maximumContextCharacters: Int = 4_200,
        maximumHistoryMessages: Int = 8,
        maximumHistoryCharacters: Int = 6_000
    ) {
        self.maximumContextCharacters = maximumContextCharacters
        self.maximumHistoryMessages = maximumHistoryMessages
        self.maximumHistoryCharacters = maximumHistoryCharacters
    }

    /// Characters the whole prompt may use: system message, history and the
    /// user's turn together.
    var promptCharacters: Int {
        Int(Double(contextWindowTokens - answerTokens - headroomTokens) * charactersPerToken)
    }

    /// The largest system message: instructions, evidence blocks and profile.
    var maximumSystemCharacters: Int {
        maximumInstructionCharacters
            + maximumProfileCharacters
            + maximumEvidenceCharacters
            + maximumEvidenceItems * maximumEvidenceBlockOverheadCharacters
    }

    /// The largest attached context as it appears in the user's turn.
    var maximumAttachedTurnCharacters: Int {
        attachedTurnCharacters(forContextOf: maximumContextCharacters)
    }

    /// History characters left when every other part is at its maximum and
    /// the question is within its reserve.
    var minimumHistoryCharacters: Int {
        promptCharacters
            - maximumSystemCharacters
            - maximumAttachedTurnCharacters
            - reservedQuestionCharacters
    }

    func estimatedTokens(forCharacters count: Int) -> Int {
        Int((Double(count) / charactersPerToken).rounded(.up))
    }

    func boundedContext(_ attachments: [ContextAttachment]) -> String {
        String(attachments.map(\.promptLine).joined(separator: "\n").prefix(maximumContextCharacters))
    }

    /// The most recent messages that fit `characterBudget`, oldest first, at
    /// most `maximumHistoryMessages` of them. Messages are kept whole from the
    /// newest backwards; the first one that does not fit keeps its beginning,
    /// and everything older is dropped.
    ///
    /// - Parameter characterBudget: `nil` uses `maximumHistoryCharacters`.
    func boundedHistory(
        _ history: [ChatMessage],
        characterBudget: Int? = nil
    ) -> [ChatMessage] {
        var remaining = max(0, characterBudget ?? maximumHistoryCharacters)
        var kept = [ChatMessage]()
        for message in history.suffix(maximumHistoryMessages).reversed() {
            if message.text.count <= remaining {
                kept.append(message)
                remaining -= message.text.count
                continue
            }
            if remaining >= minimumTruncatedCharacters {
                kept.append(message.truncated(to: remaining))
            }
            break
        }
        return kept.reversed()
    }

    /// The chat messages of one turn, cut so that together they stay within
    /// `promptCharacters`.
    ///
    /// The system message is taken as given; its parts are bounded where they
    /// are built (`maximumSystemCharacters`). The attached context is cut to
    /// `maximumContextCharacters`, the question to whatever the system message
    /// and attached context leave, and the history to what is left after that.
    func messages(
        system: String,
        history: [ChatMessage],
        question: String,
        attachedContext: String
    ) -> [InferenceChatMessage] {
        let attached = String(attachedContext.prefix(maximumContextCharacters))
        let questionBudget = promptCharacters
            - system.count
            - attachedTurnCharacters(forContextOf: attached.count)
        let userTurn = ChatRequest(
            question: String(question.prefix(max(0, questionBudget))),
            attachedContext: attached
        ).modelPrompt
        let historyBudget = min(
            maximumHistoryCharacters,
            promptCharacters - system.count - userTurn.count
        )
        return [.system(system)]
            + boundedHistory(history, characterBudget: historyBudget).map { message in
                InferenceChatMessage(
                    role: message.role == .user ? .user : .assistant,
                    content: message.text
                )
            }
            + [.user(userTurn)]
    }

    /// Characters an attached context of `count` characters adds to the user's
    /// turn: itself, its label and the lines between them.
    private func attachedTurnCharacters(forContextOf count: Int) -> Int {
        count == 0 ? 0 : count + ChatRequest.attachedContextLabel.count + 3
    }
}

private extension ChatMessage {
    func truncated(to count: Int) -> ChatMessage {
        ChatMessage(
            id: id,
            role: role,
            text: String(text.prefix(count)),
            createdAt: createdAt,
            groundingSourceIDs: groundingSourceIDs,
            groundingChunkIDs: groundingChunkIDs
        )
    }
}
