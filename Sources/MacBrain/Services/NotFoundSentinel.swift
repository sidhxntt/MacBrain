import Foundation

/// The line the model is told to reply with when the source blocks it was
/// given do not contain the answer. It is a signal between the model and
/// `StreamingChatResponder` only: the user, the cache and the conversation
/// history get `reply(evidence:scope:)` instead, never the token.
enum NotFoundSentinel {
    /// Cannot occur in ordinary prose or source text.
    static let token = "NOT_IN_SOURCES"

    /// Text other than the token that a reply may carry and still count as
    /// "not found": a short remark, not an answer.
    static let maximumRemarkCharacters = 200

    /// How `reply(evidence:scope:)` opens.
    static let replyOpening = "I couldn't find the answer to that in"

    /// Evidence items listed under the reply as closest matches.
    static let maximumClosestMatches = 3

    /// The token as models write it: with Markdown-escaped underscores, or
    /// with spaces or hyphens for underscores when in capitals.
    private static let pattern = #"NOT[\\_ \-]{1,3}IN[\\_ \-]{1,3}SOURCES|not\\?_in\\?_sources"#

    /// True when `answer` is the model saying the sources do not contain the
    /// answer.
    ///
    /// The token may be wrapped in Markdown and followed by a short remark. A
    /// reply that opens with the token counts unless a substantial cited
    /// answer follows it. A token further in counts only when the whole reply
    /// is short and cites nothing; inside a cited answer it marks one missing
    /// detail and the answer stands (see `redacting`).
    ///
    /// - Parameter isCited: Whether `answer` cites the evidence it was given.
    static func isReply(_ answer: String, isCited: Bool) -> Bool {
        guard let range = answer.range(of: pattern, options: .regularExpression) else { return false }
        let before = remark(answer[..<range.lowerBound])
        let after = remark(answer[range.upperBound...])
        let isShort = before.count + after.count <= maximumRemarkCharacters
        return before.isEmpty ? isShort || !isCited : isShort && !isCited
    }

    /// `text` with every occurrence of the token replaced by plain words, for
    /// an answer that is shown although the model used the token inside it.
    /// A token on its own after one that says the same in words
    /// ("Nothing confirms it yet. NOT_IN_SOURCES") is left out.
    static func redacting(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?i)(\b(?:no|not|nothing|none)\b[^\n]*[.!?](?: ?\[[a-z]\d+\])*)\s+[*_`]*(?-i:"# + pattern + #")[*_`]*(?:[.!]|$)"#,
            with: "$1",
            options: .regularExpression
        ).replacingOccurrences(
            of: pattern,
            with: "not found in the connected sources",
            options: .regularExpression
        )
    }

    /// What the user is told instead of the model's reply: one sentence, then
    /// the closest evidence the model was shown as source cards to open.
    ///
    /// - Parameter scope: The sources the question was limited to, if any.
    static func reply(
        evidence: [RetrievalEvidence],
        scope: Set<SourceConnectorKind>?
    ) -> String {
        let closest = CitationValidator.renderedSources(
            for: Array(evidence.prefix(maximumClosestMatches)),
            heading: ChatCitationCard.closestMatchesHeading
        )
        let sentence = "\(replyOpening) \(place(for: scope))."
        return closest.isEmpty ? sentence : "\(sentence)\n\n\(closest)"
    }

    /// How a reply names the sources a question was limited to.
    static func place(for scope: Set<SourceConnectorKind>?) -> String {
        let names = (scope ?? []).map(\.displayName).sorted()
        switch names.count {
        case 0: return "your connected sources"
        case 1: return names[0]
        case 2, 3: return names.dropLast().joined(separator: ", ") + " or " + names[names.count - 1]
        default: return "the selected connected sources"
        }
    }

    /// `text` without the whitespace, Markdown and punctuation a model wraps
    /// the token in.
    private static func remark(_ text: Substring) -> String {
        text.trimmingCharacters(in: wrapping)
    }

    private static let wrapping = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "*_`#>-\"'“”‘’.:()[]"))
}
