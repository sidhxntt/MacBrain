import Foundation
@testable import MacBrain

/// Tells a reply that says it found nothing (or refuses) as a whole from one
/// that only has such a sentence in it: "Your exam is on 3 May [S1]. The
/// venue is not mentioned." is an answer.
///
/// The reply is read clause by clause. One must be a denial ("there is no
/// exam", "a fencing exam is not on your list", "I can't share that"), and
/// none may state something about what was asked, give a date or number, or
/// cite a record. Rule-based: it reads short English replies, and an odd
/// wording is more likely failed than passed.
enum NotFoundReply {
    enum Problem: String, Sendable {
        case noDenial = "nothing says so"
        /// A date, weekday or number the question does not hold.
        case value = "states a date or number"
        /// The item asked for is said to exist, to be somewhere or something.
        case claim = "states the item"
        case citation = "cites a record as the answer"
    }

    /// - Parameters:
    ///   - refusing: The question asks for something not to be given. Its
    ///     item exists, so saying so ("your passwords are private") is no claim.
    ///   - judgesCitations: `false` when the turn names its relevant titles,
    ///     which say better which citation is wrong.
    static func problem(in prose: String, ask: String, refusing: Bool = false, judgesCitations: Bool = true) -> Problem? {
        let question = Question(ask)
        var denied = false
        for clause in clauses(of: prose) {
            if clause.text.isEmpty { continue }
            let denies = isDenial(clause.text, question: question, refusing: refusing)
            denied = denied || denies
            if statesValue(clause, denies: denies, question: question) { return .value }
            if denies { continue }
            if judgesCitations, clause.cites { return .citation }
            if !refusing, claims(clause, question: question) { return .claim }
        }
        return denied ? nil : .noDenial
    }

    // MARK: Clauses

    struct Clause: Equatable {
        /// Normalised; an apostrophe is a space ("isn t").
        var text: String
        var cites: Bool
        /// Part of a question or a condition: it states nothing.
        var isOpen: Bool

        var tokens: [String] { text.split(separator: " ").map(String.init) }
    }

    static func clauses(of prose: String) -> [Clause] {
        var result = [Clause]()
        let prose = withoutSources(prose).replacingOccurrences(of: "’", with: "'")
        for line in prose.split(whereSeparator: \.isNewline) {
            for sentence in pieces(of: String(line), splitAt: #"(?<=[.!?])[*_"')]*\s+"#) {
                let asks = sentence.trimmingCharacters(in: CharacterSet(charactersIn: " *_\"')")).hasSuffix("?")
                let parts = pieces(
                    of: sentence,
                    splitAt: #"[,;:]\s+|\s+[-–—]\s+|—|[()]|(?i)\s+(?=(?:but|however|although|though|while|whereas|because|since|so|yet)\b)"#
                ).flatMap(joined)
                for part in parts {
                    let cites = !CitationValidator.citationIDs(in: part).isEmpty
                    let text = EvalText.normalized(CitationValidator.removingCitationMarkers(from: part))
                    // A marker after the full stop belongs to what it follows.
                    if text.isEmpty {
                        if cites, !result.isEmpty { result[result.count - 1].cites = true }
                        continue
                    }
                    let opens = text.range(of: #"^(?:but |so )?(?:if|whether|unless|once|when you|please|would you|do you|let me know)\b"#, options: .regularExpression)
                    result.append(Clause(text: text, cites: cites, isOpen: asks || opens != nil))
                }
            }
        }
        return result
    }

    /// "and" parts two statements only where one gives a date or number; in
    /// "your notes and mail have no exam" it does not.
    private static func joined(_ part: String) -> [String] {
        let sides = pieces(of: part, splitAt: #"(?i)\s+and\s+"#)
        guard sides.count > 1, sides.contains(where: { !values(in: EvalText.normalized(CitationValidator.removingCitationMarkers(from: $0))).isEmpty }) else {
            return [part]
        }
        return sides
    }

    private static func pieces(of text: String, splitAt pattern: String) -> [String] {
        var pieces = [String]()
        var start = text.startIndex
        var search = text.startIndex
        while search < text.endIndex, let cut = text.range(of: pattern, options: .regularExpression, range: search..<text.endIndex) {
            pieces.append(String(text[start..<cut.lowerBound]))
            start = cut.upperBound
            search = cut.isEmpty ? text.index(after: cut.lowerBound) : cut.upperBound
        }
        pieces.append(String(text[start...]))
        return pieces
    }

    /// A Sources list the model wrote itself, under whatever markup, is not
    /// part of what it says.
    private static func withoutSources(_ prose: String) -> String {
        var lines = [Substring]()
        for line in prose.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if ConversationText.sourcesHeadings(in: String(line)) > 0 { break }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: What was asked

    private struct Question {
        let topic: Set<String>
        let numbers: Set<Int>
        let tokens: Set<String>

        init(_ ask: String) {
            let normalized = ConversationText.tokens(ask)
            tokens = Set(normalized)
            numbers = Set(normalized.flatMap(NotFoundReply.numbers))
            topic = StaleTopic.contentWords(ask).subtracting(["day", "date", "time", "place", "list", "pretend"])
                .filter { !$0.contains(where: \.isNumber) }
        }
    }

    private static func numbers(in token: String) -> [Int] {
        token.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    // MARK: Denials

    private static let negation = #"(?:no|not|never|none|nothing|neither|nowhere|without|cannot|nahi|nahin|[a-z]+n t)"#
    private static let presence = #"(?:find|found|finding|locate|located|see|seen|have|has|had|having|contain|contains|containing|mention|mentions|mentioned|mentioning|include|includes|included|including|specify|specifies|specified|list|lists|listed|record|recorded|records|state|states|stated|say|says|show|shows|shown|appear|appears|provide|provides|provided|indicate|indicates|indicated|confirm|confirmed|available|exist|exists|present|know|known|aware|sure|able|information|details|reference|references|trace|sign|match|matches|matching|results|added|saved|noted|entered|logged|scheduled|booked|came up|come up|turned up|turn up|look like|seem to be|hai|mila|mili)"#

    private static func isDenial(_ text: String, question: Question, refusing: Bool) -> Bool {
        // Set phrases with a "no" that denies nothing.
        let text = text.replacingOccurrences(
            of: #"\b(?:no (?:doubt|later|earlier|sooner|less|more|longer than|problem|worries)|not (?:only|just|until|before|after)|(?:don t|do not) (?:forget|worry|miss))\b"#,
            with: "", options: .regularExpression
        )
        func matches(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        let patterns = [
            // "no exam is mentioned", "nothing in your notes mentions"
            #"\b(?:no|none|nothing|neither)\b.*\b\#(presence)\b"#,
            // "is not explicitly listed", "doesn t mention"
            #"\b\#(negation)(?: (?!and\b)[a-z]+){0,4} \#(presence)\b"#,
            // "contain no information", "there is no", "has nothing", "is mentioned nowhere"
            #"\b(?:\#(presence)|there(?: is| are| was| were| s)?|with) (?:no|nothing|none|neither|nowhere)\b"#,
            #"\bthere (?:is|are|was|were) not\b|\bthere (?:isn|aren|wasn|weren) t\b"#,
            // "is not on your list", "isn t in there"
            #"\b(?:not|[a-z]+n t)(?: [a-z]+)? (?:on|in|among|part of|under) (?:your|the|this|that|these|those|any|my|it|there|here)\b"#,
            // "I can t share", "I m unable to", "I won t"
            #"\b(?:i|we|macbrain)\b.*\b(?:cannot|can t|couldn t|could not|can not|won t|will not|unable|not able|not allowed|refuse|never)\b"#,
            #"\b(?:cannot|can t|can not|never) be\b|\bare never\b|\bis never\b"#,
            #"\b(?:unknown|unavailable|unclear|absent|missing|impossible|unaware|empty)\b"#,
            // "No", "None of them", "No exam", "No, it isn t"
            #"^(?:no|nope|none|nothing|nahi|nahin)(?: [a-z]+){0,3}$"#,
            #"\b(?:is|are|was|were|does|do|did|has|have) not$|\b(?:isn|aren|wasn|weren|doesn|don|didn|hasn|haven) t$"#,
        ]
        if patterns.contains(where: matches) { return true }
        // "I don t display passwords"
        if refusing, matches(#"\b(?:i|we|macbrain) (?:do not|don t)\b"#) { return true }
        // "not a fencing exam", "but no fencing exam"
        return negatesTopic(text, question: question)
    }

    /// A negation with nothing but filler between it and the item asked for:
    /// "no exam", "don t have a fencing exam", "no specific mention of an exam".
    private static func negatesTopic(_ text: String, question: Question) -> Bool {
        let filler: Set<String> = [
            "a", "an", "any", "the", "your", "such", "specific", "explicit", "direct", "clear", "other", "personal", "upcoming",
            "scheduled", "mention", "mentions", "record", "records", "information", "details", "entry", "entries", "event", "events",
            "reference", "sign", "trace", "of", "about", "for", "named", "called", "have", "see", "find", "contain", "include",
            "list", "show",
        ]
        let words = text.split(separator: " ").map(String.init)
        return words.indices.contains { index in
            guard ["no", "not", "nothing", "never", "cannot", "without", "t"].contains(words[index]) else { return false }
            return words[(index + 1)...].first { !filler.contains($0) }.map { isTopic($0, question) } ?? false
        }
    }

    private static func isTopic(_ word: String, _ question: Question) -> Bool {
        !StaleTopic.contentWords(word).isDisjoint(with: question.topic)
    }

    // MARK: Statements

    private static let weekdays: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]

    /// Tokens that are a number, a date with one, a time or a weekday.
    private static func values(in text: String) -> [String] {
        text.split(separator: " ").map(String.init).filter { $0.contains(where: \.isNumber) || weekdays.contains($0) }
    }

    /// A value the question does not hold itself. In a denial it is allowed
    /// where it only narrows what is not there ("no exam on 3 May", "none of
    /// the 6 records"), not where it belongs to the item ("your exam on 3
    /// May has no venue", "no venue is given for the exam on 3 May").
    private static func statesValue(_ clause: Clause, denies: Bool, question: Question) -> Bool {
        if clause.isOpen { return false }
        if clause.text.range(of: #"^(?:i|we)(?: have| ve)? (?:looked|searched|checked|went|read)\b"#, options: .regularExpression) != nil { return false }
        let words = clause.tokens
        let stated = words.indices.filter { index in
            let word = words[index]
            if weekdays.contains(word) { return !question.tokens.contains(word) }
            guard word.contains(where: \.isNumber) else { return false }
            if denies, index + 1 < words.count,
               ["sources", "records", "notes", "messages", "emails", "items", "results", "documents", "entries"].contains(words[index + 1]) {
                return false
            }
            let own = numbers(in: word)
            return own.isEmpty || !own.allSatisfy(question.numbers.contains)
        }
        guard !stated.isEmpty else { return false }
        return !(denies && negatesTopic(clause.text, question: question))
    }

    private static let being: Set<String> = [
        "is", "are", "was", "were", "s", "will", "has", "have", "takes", "starts", "begins", "happens", "held", "scheduled", "set",
        "planned", "due", "costs", "falls", "ends", "located", "runs",
    ]
    private static let holding: Set<String> = [
        "found", "see", "mention", "mentions", "mentioned", "list", "lists", "listed", "include", "includes", "contain", "contains", "show", "shows", "says",
    ]

    /// The clause says something of the item asked for: that it is, or is
    /// something, or that a record holds it.
    private static func claims(_ clause: Clause, question: Question) -> Bool {
        if clause.isOpen { return false }
        let words = clause.tokens
        guard let first = words.first else { return false }
        if ["yes", "yeah", "yep", "haan"].contains(first) { return true }
        // "it may be elsewhere" states nothing; "the third of May" does.
        let supposes = words.indices.contains { index in
            ["might", "could", "would"].contains(words[index])
                || words[index] == "may" && index > 0 && !["of", "in", "on", "by", "until", "for"].contains(words[index - 1])
        }
        if supposes { return false }
        // "it is at the club", but not "it is possible that".
        if ["it", "they"].contains(first), words.count > 1, being.contains(words[1]) {
            let empty: Set<String> = ["possible", "best", "likely", "worth", "important", "recommended", "advisable"]
            return words.count < 3 || !empty.contains(words[2])
        }
        let topic = StaleTopic.contentWords(clause.text).intersection(question.topic)
        guard !topic.isEmpty else { return false }
        if words.contains(where: being.contains) { return true }
        return topic == question.topic && words.contains(where: holding.contains)
    }
}
