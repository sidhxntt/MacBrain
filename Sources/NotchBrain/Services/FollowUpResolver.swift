import Foundation

/// What a follow-up question takes from the conversation it continues.
struct FollowUpContext: Equatable, Sendable {
    /// The earlier user questions this one continues, oldest first.
    let earlierQuestions: [String]
    /// The earlier questions followed by the new one: what retrieval searches
    /// for. Only user questions go in; never assistant text.
    let retrievalQuery: String
    /// Index chunks the previous answer cited, in citation order.
    let citedChunkIDs: [UUID]
}

/// Decides whether a question continues the previous source-grounded answer
/// ("when is it due?") or stands on its own ("when is my dentist appointment?").
///
/// Retrieval runs afresh either way. A follow-up is searched together with the
/// questions it continues, because on its own it does not say what it is about.
/// The test is deliberately shallow (word lists, no parser): a short question
/// continues the conversation when it opens like a continuation, has no
/// content word of its own, or points back with a pronoun it does not resolve
/// itself.
struct FollowUpResolver: Sendable {
    /// Longer questions carry enough words to be searched on their own.
    static let maximumTokens = 12
    /// How far back a chain of follow-ups is followed to the question that
    /// named the topic.
    static let maximumEarlierQuestions = 3
    /// Bounds what one earlier question adds to the retrieval query.
    static let maximumEarlierQuestionCharacters = 400

    /// `nil` when `question` stands on its own, or when the previous answer
    /// cited no local source.
    func resolve(question: String, conversation: [ChatMessage]) -> FollowUpContext? {
        guard let previousAnswer = conversation.last(where: { $0.role == .assistant }),
              !previousAnswer.groundingSourceIDs.isEmpty else {
            return nil
        }
        let asked = conversation.filter { $0.role == .user }.map(\.text)
        guard continuesConversation(question, after: asked.last) else { return nil }

        // "When is it due?" then "Who approved it?": walk back until a question
        // that stands on its own, which is the one that named the topic.
        var earlier = [String]()
        var seen: Set<String> = [SourceVocabulary.normalize(question).text]
        for index in asked.indices.reversed() {
            let candidate = asked[index]
            if seen.insert(SourceVocabulary.normalize(candidate).text).inserted {
                earlier.insert(candidate, at: 0)
            }
            let before = index > asked.startIndex ? asked[index - 1] : nil
            guard earlier.count < Self.maximumEarlierQuestions,
                  continuesConversation(candidate, after: before) else { break }
        }

        let query = earlier.map { String($0.prefix(Self.maximumEarlierQuestionCharacters)) } + [question]
        return FollowUpContext(
            earlierQuestions: earlier,
            retrievalQuery: query.joined(separator: "\n"),
            citedChunkIDs: previousAnswer.groundingChunkIDs
        )
    }

    /// Whether `question` reads as a continuation, judged by its wording alone.
    /// `previousQuestion` tells which of its nouns are new to the conversation.
    func continuesConversation(_ question: String, after previousQuestion: String?) -> Bool {
        let prompt = SourceVocabulary.normalize(question)
        guard prompt.tokens.count <= Self.maximumTokens else { return false }
        let tokens = Array(prompt.tokens.drop(while: Self.leadIns.contains))
        guard !tokens.isEmpty, !prompt.containsAnyPhrase(Self.selfContainedIdioms) else { return false }

        let text = tokens.joined(separator: " ")
        if Self.continuationOpeners.contains(where: { text == $0 || text.hasPrefix($0 + " ") })
            || prompt.containsAnyPhrase(Self.continuationPhrases) {
            return true
        }
        // "When?", "How much?", "Why not?": nothing here can be searched for.
        if tokens.allSatisfy(Self.functionWords.contains) { return true }

        guard let reference = tokens.indices.first(where: { Self.pointsBack(at: $0, in: tokens) }) else {
            return false
        }
        let earlierTokens = Set(previousQuestion.map { SourceVocabulary.normalize($0).tokens } ?? [])
        return !Self.namesItsOwnAntecedent(tokens, before: reference, earlierTokens: earlierTokens)
    }

    /// True when the word at `index` refers to something outside the question.
    private static func pointsBack(at index: Int, in tokens: [String]) -> Bool {
        let previous = index > 0 ? tokens[index - 1] : nil
        let next = index + 1 < tokens.count ? tokens[index + 1] : nil
        switch tokens[index] {
        case "it", "its", "they", "them", "their", "theirs", "he", "him", "his",
             "she", "her", "hers", "those":
            return true
        case "this", "these":
            // "this week" and "this Mac" point at the present, not at the conversation.
            return next.map { !presentNouns.contains($0) } ?? true
        case "that":
            return !introducesClause(thatAt: index, in: tokens)
        case "there":
            // "Who else was there?" refers back; "is there a meeting" does not.
            return next == nil
        case "one", "ones":
            return previous.map(oneSelectors.contains) ?? false
        default:
            return false
        }
    }

    /// "the email that Sam sent", "did Sam say that the launch moved": `that`
    /// joins a clause to the words before it instead of pointing back.
    private static func introducesClause(thatAt index: Int, in tokens: [String]) -> Bool {
        guard index > 0, isContentWord(tokens[index - 1]) else { return false }
        let followsNounPhrase = (max(0, index - 3)..<(index - 1)).contains { determiners.contains(tokens[$0]) }
        let precedesSubject = index + 1 < tokens.count && clauseSubjects.contains(tokens[index + 1])
        return followsNounPhrase || precedesSubject
    }

    /// True when the pronoun at `reference` refers to something the question
    /// itself introduced, in words the previous question did not use.
    private static func namesItsOwnAntecedent(
        _ tokens: [String],
        before reference: Int,
        earlierTokens: Set<String>
    ) -> Bool {
        func isNew(_ token: String) -> Bool {
            isContentWord(token) && !earlierTokens.contains(token)
        }

        // "When is my dentist appointment and who booked it?": a new noun
        // phrase, then a new clause before the pronoun. A phrase that repeats
        // a word of the previous question ("the plumber") is still about it.
        for index in 0..<reference where determiners.contains(tokens[index]) {
            var end = index + 1
            while end < reference, isContentWord(tokens[end]) { end += 1 }
            let nounPhrase = tokens[(index + 1)..<end]
            guard !nounPhrase.isEmpty, nounPhrase.allSatisfy(isNew) else { continue }
            if tokens[end..<reference].contains(where: clauseBreaks.contains) { return true }
        }

        // "Did Sam reply and what did he say?": a clause of new words, then a
        // conjunction before the pronoun.
        if let conjunction = tokens[..<reference].lastIndex(where: conjunctions.contains) {
            return tokens[..<conjunction].filter(isNew).count >= 2
        }
        return false
    }

    private static func isContentWord(_ token: String) -> Bool {
        token.count > 1 && !functionWords.contains(token) && !speakerWords.contains(token)
    }

    /// Words that only hand the turn over; ignored at the start of a question.
    private static let leadIns: Set<String> = [
        "and", "but", "so", "ok", "okay", "also", "well", "now", "oh", "hmm", "right",
        "great", "thanks", "please",
    ]

    /// Openers that ask for more of the same, matched at the start.
    private static let continuationOpeners = [
        "what about", "how about", "more about", "more on", "go on", "keep going", "continue",
    ]

    /// Requests for more of the same, matched anywhere.
    private static let continuationPhrases = [
        "tell me more", "say more", "more details", "more detail", "elaborate",
        "what else", "anything else", "explain more", "explain further",
    ]

    /// `it` without a referent; these questions stand on their own.
    private static let selfContainedIdioms = [
        "what time is it", "what day is it", "what date is it", "is it raining",
        "is it going to rain", "how is it going", "how s it going",
    ]

    /// Words that carry no topic. A question made only of these is elliptical.
    private static let functionWords: Set<String> = [
        "what", "when", "where", "who", "whom", "whose", "which", "why", "how",
        "is", "are", "was", "were", "be", "been", "do", "does", "did", "can", "could",
        "will", "would", "should", "shall", "may", "might", "must", "has", "have", "had",
        "it", "its", "that", "this", "these", "those", "they", "them", "their", "theirs",
        "he", "him", "his", "she", "her", "hers", "one", "ones", "there", "here",
        "a", "an", "the", "and", "or", "but", "so", "if", "of", "for", "to", "in", "on",
        "at", "by", "with", "about", "from", "than", "as", "since", "until",
        "much", "many", "more", "most", "else", "also", "too", "not", "no", "yes",
        "then", "again", "really", "exactly", "long", "often", "far", "soon", "old", "come",
        "s", "t", "re", "ve", "ll", "d", "m",
    ]

    /// The user and the assistant. Not topics, but a question about them
    /// ("what can you do") is not elliptical either.
    private static let speakerWords: Set<String> = [
        "i", "me", "my", "mine", "we", "us", "our", "you", "your",
    ]

    private static let determiners: Set<String> = ["the", "a", "an", "my", "our", "your"]

    private static let clauseSubjects: Set<String> = [
        "the", "a", "an", "my", "our", "i", "we", "you", "he", "she", "they", "it", "there",
    ]

    /// Words that start a new clause after a noun phrase.
    private static let clauseBreaks: Set<String> = [
        "and", "but", "or", "so", "because", "if", "while", "whether",
        "is", "are", "was", "were", "does", "did", "can", "could", "will", "would", "should",
    ]

    private static let conjunctions: Set<String> = ["and", "but", "or", "because"]

    private static let oneSelectors: Set<String> = [
        "which", "that", "this", "first", "second", "third", "last", "other", "same", "another",
    ]

    /// After `this`/`these`: the present moment or the Mac itself.
    private static let presentNouns: Set<String> = [
        "week", "weekend", "month", "year", "morning", "afternoon", "evening", "quarter",
        "summer", "winter", "spring", "fall", "autumn", "monday", "tuesday", "wednesday",
        "thursday", "friday", "saturday", "sunday", "mac", "macbook", "computer", "machine",
        "laptop", "device", "repo", "repository", "folder", "project", "app",
    ]
}
