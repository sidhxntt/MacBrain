import Foundation

/// Finds a cited reply that gives no answer: with its citation markers
/// removed, its prose holds no word beyond the question's own words and
/// function words ("The site you used is in [S6]."). The citation marker
/// stands in for the answer, so the citation support check has no claim to
/// fail, yet the user is told nothing the question did not already say.
///
/// A reply to a yes/no or either/or question may restate the question and
/// still answer it ("Your appointment is on Tuesday [S1]." to "Is my
/// appointment on Tuesday?"), and so may a reply that says yes, no or not;
/// both are exempt.
///
/// A speaker word ("you", "your") is content when the question has none:
/// it then answers a who or whose question ("You booked the flight [S1]."
/// to "Who booked the flight?"). When the question has one ("Which site did
/// I use …"), the reply's speaker words only turn the question around.
///
/// A single letter is content too: it can be the whole answer ("Your
/// flight leaves from gate B [S1]."). The contraction and possessive
/// fragments ("it's", "Dana's") are function words already.
///
/// Pure and text-only: it never logs and never sees the blocks.
enum ContentFreeReplyCheck {
    static func isContentFree(_ reply: String, question: String) -> Bool {
        guard !isPolar(question) else { return false }
        let prose = CitationValidator.removingCitationMarkers(from: reply)
        guard !statesPolarity(prose) else { return false }
        let questionWords = words(in: question)
        let asked = Set(questionWords.map(stem))
        let questionNamesASpeaker = questionWords.contains(where: speakerWords.contains)
        return words(in: prose).allSatisfy { word in
            if word.allSatisfy(\.isNumber) { return asked.contains(word) }
            if speakerWords.contains(word) { return questionNamesASpeaker }
            return replyFunctionWords.contains(word) || asked.contains(stem(word))
        }
    }

    /// The correction sent with the one corrective request a content-free
    /// reply gets. It names nothing of the reply or the blocks.
    static let correction =
        "Your previous reply only restated the question and pointed to a source block; it did not give the answer itself. Give the answer itself: name it in the words of the source block it comes from, such as its title or the text of its CONTENT, and end each sentence with that block's citation ID. If the source blocks do not contain the answer, reply with exactly \(NotFoundSentinel.token)."

    // MARK: Words

    /// Lowercased, diacritic-folded runs of letters and digits.
    static func words(in text: String) -> [String] {
        text.lowercased()
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// A light English stem, so "booked" and "book", or "sites" and "site",
    /// count as the same word. Only ever compared with another stem.
    static func stem(_ word: String) -> String {
        guard !word.allSatisfy(\.isNumber) else { return word }
        var stem = word
        for suffix in ["ing", "ers", "er", "ed", "es", "s"] where stem.hasSuffix(suffix) && stem.count - suffix.count >= 2 {
            stem.removeLast(suffix.count)
            break
        }
        if stem.hasSuffix("e"), stem.count > 2 { stem.removeLast() }
        return stem
    }

    // MARK: Exemptions

    /// A yes/no or either/or question: one that opens with an auxiliary verb
    /// ("Did I book …") or with whether or if ("Check whether …"), or asks
    /// "X or Y". Inside a which or what question ("Which site tracks whether
    /// the game is out?") whether and if only describe the thing asked for.
    static func isPolar(_ question: String) -> Bool {
        let tokens = words(in: question)
        if tokens.contains("or") { return true }
        guard let opening = tokens.first(where: { !openingFillers.contains($0) }) else { return false }
        if auxiliaries.contains(opening) { return true }
        guard let condition = tokens.firstIndex(where: { ["whether", "if"].contains($0) }) else { return false }
        return !tokens[..<condition].contains(where: openQuestionWords.contains)
    }

    private static let openQuestionWords: Set<String> = [
        "which", "what", "who", "whom", "whose", "when", "where", "why", "how",
    ]

    /// The reply says yes, no, or not.
    private static func statesPolarity(_ prose: String) -> Bool {
        let lowered = prose.lowercased()
        if lowered.contains("n't") || lowered.contains("n\u{2019}t") { return true }
        return words(in: prose).contains(where: polarityWords.contains)
    }

    private static let polarityWords: Set<String> = [
        "yes", "no", "not", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "cannot",
    ]

    private static let auxiliaries: Set<String> = [
        "is", "are", "was", "were", "am", "do", "does", "did", "can", "could", "will", "would",
        "should", "shall", "has", "have", "had", "may", "might", "must", "isn", "aren", "wasn",
        "weren", "don", "doesn", "didn", "won", "hasn", "haven",
    ]

    private static let openingFillers: Set<String> = [
        "so", "and", "but", "hey", "ok", "okay", "also", "then", "well", "um", "quick", "question",
    ]

    /// The speakers: the user and the assistant, in either person.
    private static let speakerWords: Set<String> = FollowUpResolver.speakerWords
        .union(["yourself", "myself", "ours", "yours", "ourselves", "yourselves"])

    /// Words that carry no answer of their own: function words, what the
    /// user asks the assistant to do, and words that only point at a source
    /// block ("mentioned in", "the note that contains it", "according to").
    /// Speaker words are judged apart, against the question.
    private static let replyFunctionWords: Set<String> = FollowUpResolver.functionWords
        .subtracting(speakerWords)
        .union(FollowUpResolver.requestVerbs)
        .union([
            "am", "being", "into", "onto", "over", "under", "after", "before", "during", "between",
            "through", "via", "per", "within", "just", "only", "some", "any", "all", "each", "every",
            "both", "other", "such", "own", "same", "very", "while", "up", "out", "off", "down", "now",
            "currently", "recently", "previously", "ago", "something", "someone", "anything", "thing",
            "things", "named", "called", "titled", "labeled",
            "labelled", "contain", "contains", "contained", "containing", "hold", "holds", "holding", "mention",
            "mentions", "mentioning", "include", "includes", "included", "including", "mentioned", "listed", "shown", "found", "noted", "stated", "say", "says", "said",
            "told", "according", "block", "blocks", "source", "sources", "record", "records", "entry",
            "entries", "item", "items", "document", "documents", "answer", "information", "info",
            "detail", "details", "evidence", "content", "see", "refer", "reference", "referenced",
            "provided", "given", "based", "following", "below", "above", "specific", "specifically",
            "particular", "actually", "indeed", "appears", "seems", "likely",
        ])
}
