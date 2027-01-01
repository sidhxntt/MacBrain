import Foundation

/// Which earlier exchanges a question's prompt carries, and how they read.
///
/// A turn is a question and its answer: they reach the model together or not
/// at all. A question left without its answer is answered again, whatever the
/// new question asks. A question answered from records carries only the
/// exchanges it continues (`FollowUpResolver`), or none; one answered without
/// records carries at least the exchange just before it.
enum ConversationHistory {
    /// The exchanges whose questions `questionIDs` names, oldest first.
    ///
    /// - Parameter allowsSourceContent: `false` for a prompt without local
    ///   evidence: an exchange answered from the user's sources stays out of
    ///   it whole.
    static func messages(
        continuing questionIDs: Set<UUID>,
        in conversation: [ChatMessage],
        allowsSourceContent: Bool
    ) -> [ChatMessage] {
        PromptBudgetPolicy.exchanges(in: conversation).flatMap { exchange -> [ChatMessage] in
            guard let question = exchange.first, question.role == .user, questionIDs.contains(question.id) else { return [] }
            let answers = exchange.dropFirst()
            guard allowsSourceContent || !answers.contains(where: \.drawsOnSources) else { return [] }
            // An answer repeats what records say, and a question may be
            // pasted: neither may bring a secret or a delimiter along.
            let shown = ([question] + answers.map { $0.replacingText(with: promptText(ofAnswer: $0.text)) })
                .map { $0.replacingText(with: EvidencePromptFormatter.historyText(of: $0)) }
                .filter { !$0.text.allSatisfy(\.isWhitespace) }
            return shown.contains { $0.role == .assistant } ? shown : []
        }
    }

    /// An earlier answer as the model is shown it: its prose. The source list
    /// under it is the app's, and the model copies that format instead of
    /// citing; and a reply given in place of an answer is one sentence.
    private static func promptText(ofAnswer text: String) -> String {
        switch AnswerState(of: text) {
        case .relatedSources, .failed: return unansweredText
        case .answer, .notFound: break
        }
        let cards = ChatCitationCard.parse(from: text)
        let prose = AnswerPresentation.prose(of: text, cards: cards)
        // Stored chats may hold an answer from before credentials were hidden.
        return cards.first { CredentialListMask.isCredentialList($0.title) }
            .map { SecretRedactor.redact(prose, recordTitle: $0.title) } ?? prose
    }

    /// Whether an answer only says that nothing was found or confirmed. The
    /// records listed under it are what was looked at, not what it is about.
    static func isFallback(_ text: String) -> Bool { AnswerState(of: text) != .answer }

    /// Stands in for an answer that was only a fallback.
    static let unansweredText = "I couldn't confirm an answer to that."
}
