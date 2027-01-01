import Foundation

/// What kind of reply an assistant message is, read from the fixed texts the
/// responders open those replies with. The view designs each state; nothing
/// but the text is stored.
enum AnswerState: Equatable, Sendable {
    /// An ordinary answer.
    case answer
    /// The sources were searched and do not hold the answer.
    case notFound
    /// Related sources were found, but no answer they support.
    case relatedSources
    /// The local model could not reply.
    case failed

    init(of text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func opens(_ openings: [String]) -> Bool { openings.contains { text.hasPrefix($0) } }
        if opens([AnswerFallback.relatedSourcesSentence] + AnswerFallback.legacyExcerptOpenings) {
            self = .relatedSources
        } else if opens([
            NotFoundSentinel.replyOpening,
            StreamingChatResponder.scopedNoEvidenceOpening,
            StreamingChatResponder.personalQuestionNotFoundMessage,
        ]) {
            self = .notFound
        } else if opens([
            StreamingChatResponder.providerUnavailableMessage, ChatStore.failureOpening,
            AnswerFallback.modelUnavailableSentence,
        ]) {
            self = .failed
        } else {
            self = .answer
        }
    }
}

/// A reply given in place of an answer. The one place its text is written:
/// callers decide when a fallback applies and pass what was retrieved; the
/// result is one plain sentence and the closest sources, never excerpts.
/// `AnswerState` recognises the text when it is shown.
enum AnswerFallback: Equatable, Sendable {
    /// The sources searched do not hold the answer. `scope`: the sources the
    /// question was limited to, if any.
    case notFound(scope: Set<SourceConnectorKind>?)
    /// The sources look related, but no reply could be backed by them.
    case relatedSources
    /// The sources look related, but the local model that would answer from
    /// them is not running.
    case modelUnavailable

    static let modelUnavailableSentence =
        "The local model isn't available, so I can only point to related items. Check Ollama in Settings, then try again."
    static let relatedSourcesSentence =
        "I found related items, but couldn't confirm an answer from them."

    /// How replies that listed raw excerpts opened, in chats stored before
    /// this type existed. They are shown as `relatedSources`.
    static let legacyExcerptOpenings = [
        "Here is the matching local evidence:",
        "I found matching local evidence:",
    ]

    /// The most sources listed under the sentence.
    static let maximumSources = 3

    /// The sources of `evidence` a fallback lists: those whose IDs are in
    /// `cited` first, each group in its order.
    static func closest(in evidence: [RetrievalEvidence], leadingWith cited: Set<String> = []) -> [RetrievalEvidence] {
        let ordered = evidence.filter { cited.contains($0.citationID) }
            + evidence.filter { !cited.contains($0.citationID) }
        return Array(ordered.prefix(maximumSources))
    }

    /// - Parameter cited: IDs of `evidence` to list first, such as those a
    ///   discarded reply cited.
    func text(evidence: [RetrievalEvidence], leadingWith cited: Set<String> = []) -> String {
        let closest = Self.closest(in: evidence, leadingWith: cited)
        switch self {
        case .notFound(let scope):
            return NotFoundSentinel.reply(evidence: closest, scope: scope)
        case .relatedSources, .modelUnavailable:
            let sentence = self == .modelUnavailable ? Self.modelUnavailableSentence : Self.relatedSourcesSentence
            let sources = CitationValidator.renderedSources(
                for: closest,
                heading: ChatCitationCard.closestMatchesHeading
            )
            return sources.isEmpty ? sentence : "\(sentence)\n\n\(sources)"
        }
    }
}
