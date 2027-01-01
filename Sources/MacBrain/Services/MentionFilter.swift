import Foundation

/// "Which of my chores mention paint?": a question that asks for the lines of
/// a record that hold a given word. The model lists every line of the record
/// instead, so it is shown only the lines that qualify.
///
/// Only a question that asks which items or lines hold the word is one. "What
/// is my total rent including maintenance?" asks for a value, and the line
/// that holds the word is not the line that holds the value.
enum MentionFilter {
    /// The word or phrase the lines must hold, or `nil` when the question is
    /// not a filter.
    static func term(in question: String) -> String? {
        guard let match = question.firstMatch(of: pattern),
              asksForItems(String(match.asked), holding: String(match.verb).lowercased()) else { return nil }
        let words = String(match.term)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: #"\s+(?:in (?:it|them|there)|at all|anywhere|by name)\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let count = words.split(whereSeparator: \.isWhitespace).count
        // A pronoun or a clause is no word to look for.
        guard (1...4).contains(count), !FollowUpResolver.functionWords.contains(words.lowercased()) else { return nil }
        // "the dentist" asks for the lines about a dentist, with or without
        // the article.
        let bare = words.split(whereSeparator: \.isWhitespace).drop { determiners.contains($0.lowercased()) }
        return bare.isEmpty ? nil : bare.joined(separator: " ")
    }

    /// Whether the words between "which" and the verb name items or lines:
    /// "of my chores", "notes do I have that", "of them", or nothing.
    ///
    /// A note mentions, contains or includes a word. A booking that includes
    /// breakfast, or a recipe that contains nuts, is a fact its record may
    /// spread over several lines, so with those verbs only things made of
    /// text count.
    private static func asksForItems(_ asked: String, holding verb: String) -> Bool {
        var tokens = Array(SourceVocabulary.normalize(asked).tokens.drop { ["me", "are", "all", "any", "some"].contains($0) })
        for tail in [["that"], ["which"], ["do", "i", "have"], ["have", "i", "got"], ["else"]] where tokens.suffix(tail.count) == tail[...] {
            tokens.removeLast(tail.count)
        }
        if tokens.first == "of" { tokens.removeFirst() }
        if tokens.isEmpty { return true }
        // The noun asked for stands before the first preposition: "notes from
        // Riya", "lines of my list".
        guard Set(tokens).isDisjoint(with: otherVerbs),
              let head = tokens.prefix(while: { !prepositions.contains($0) }).last else { return false }
        if textNouns.contains(head) { return true }
        guard verb.hasPrefix("mention") else { return false }
        let isPlural = head.count > 3 && head.hasSuffix("s") && !["ss", "us", "is"].contains(where: head.hasSuffix)
        return isPlural && !valueNouns.contains(head)
    }

    /// `evidence` with each block cut to its lines that hold `term`, and
    /// without the blocks that have none. When some of the blocks left are
    /// titled as what the question asks about ("chores"), only those stay.
    /// `nil` when no block holds the term: there is nothing to filter by.
    static func narrowed(_ evidence: [RetrievalEvidence], to term: String, question: String) -> [RetrievalEvidence]? {
        let wanted = content(of: term)
        guard !wanted.isEmpty else { return nil }
        let held = evidence.compactMap { item -> RetrievalEvidence? in
            let lines = item.excerpt.components(separatedBy: "\n")
            let kept = lines.filter { holds(wanted, in: content(of: $0)) }
            guard !kept.isEmpty else { return nil }
            return kept.count == lines.count ? item : item.replacingExcerpt(with: kept.joined(separator: "\n"))
        }
        guard !held.isEmpty else { return nil }
        let asked = askedWords(in: question, besides: wanted)
        let titled = held.filter { !asked.isDisjoint(with: words(in: $0.sourceTitle)) }
        return titled.isEmpty ? held : titled
    }

    struct Line: Equatable {
        let text: String
        let citationID: String
    }

    /// The lines that answer `question` in full, when they are known without
    /// the model: it names one record of the user's by title and a word its
    /// lines must hold, and sets no other condition. Empty otherwise: "Which
    /// of my overdue chores mention paint?" needs reading, and "Which notes
    /// mention paint?" asks for records.
    static func matchingLines(in evidence: [RetrievalEvidence], question: String) -> [Line] {
        guard let term = term(in: question), let held = narrowed(evidence, to: term, question: question),
              let title = held.first?.sourceTitle, held.allSatisfy({ $0.sourceTitle == title && !isBulk($0) }) else { return [] }
        // Only the words before "mention", without "that I have".
        let asked = askedWords(in: question.firstMatch(of: pattern).map { String($0.asked) } ?? "", besides: content(of: term))
            .subtracting(["all", "any", "some", "have", "got", "else"])
        guard !asked.isEmpty, asked.isSubset(of: words(in: title)) else { return [] }
        var seen = Set<[String]>([content(of: title)])
        var lines = [Line]()
        for item in held {
            for line in item.excerpt.components(separatedBy: "\n") where holds(content(of: term), in: content(of: line)) {
                guard line.count <= maximumLineCharacters else { return [] }
                guard seen.insert(content(of: line)).inserted else { continue }
                let bare = CitationValidator.removingCitationMarkers(from: line)
                    .replacingOccurrences(of: #"^\s*(?:[•◦▪*–-]\s+|[☐☑✓✔]\s*|\[[ xX]?\]\s*|\d{1,2}[.)]\s+)+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                lines.append(Line(text: bare, citationID: item.citationID))
            }
        }
        return lines.count <= maximumLines ? lines : []
    }

    /// Whether `answer` names each of `lines`, in whatever words around them.
    static func names(_ lines: [Line], in answer: String?) -> Bool {
        guard let answer else { return false }
        let said = Set(content(of: answer))
        return lines.allSatisfy { said.isSuperset(of: content(of: $0.text)) }
    }

    /// Longer lines are prose, which the model should sum up.
    private static let maximumLineCharacters = 200
    private static let maximumLines = 30

    private static func isBulk(_ item: RetrievalEvidence) -> Bool {
        RetrievalConfiguration.standard.bulkSourceKinds.contains(item.sourceType)
    }

    /// What the question calls the items it asks for ("April", "chores").
    /// "notes" names a source here, not what a record is called.
    private static func askedWords(in question: String, besides term: [String]) -> Set<String> {
        EvidencePresentation.matchTerms(in: question)
            .subtracting(term)
            .subtracting(FollowUpResolver.sourceWords.map(EvidencePresentation.matchKey))
    }

    private static func words(in text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber }.map { EvidencePresentation.matchKey(String($0)) }
    }

    /// The words of `text` without articles and possessives, which stand in
    /// a line or not without changing what it is about.
    private static func content(of text: String) -> [String] {
        let words = text.split { !$0.isLetter && !$0.isNumber }
        // Not the "A" of "vitamin A" or "hepatitis A vaccine".
        return words.enumerated().filter { index, word in
            !determiners.contains(word.lowercased()) || index == words.count - 1 || (index > 0 && word == "A")
        }.map { EvidencePresentation.matchKey(String($0.element)) }
    }

    private static func holds(_ phrase: [String], in line: [String]) -> Bool {
        guard line.count >= phrase.count else { return false }
        return (0...(line.count - phrase.count)).contains { Array(line[$0..<($0 + phrase.count)]) == phrase }
    }

    /// "Including" is left out: it says what a value covers.
    nonisolated(unsafe) private static let pattern =
        /(?i)^\W*(?:and\s+|so\s+)?(?:which|what|list|show|find)\b(?<asked>.*?)\s(?<verb>mention|mentions|mentioning|contain|contains|containing|include|includes)\s+(?:the\s+(?:word|name|phrase)\s+)?(?<term>.+)$/

    private static let determiners: Set<String> = ["the", "a", "an", "my", "our", "your", "his", "her", "their", "its"]
    private static let prepositions: Set<String> = [
        "of", "from", "in", "on", "about", "by", "with", "for", "at", "to", "since", "before", "after", "between",
    ]
    /// A verb before the filter's own asks for something else: "what is the
    /// rent and does it include parking".
    private static let otherVerbs: Set<String> = [
        "is", "was", "were", "do", "does", "did", "has", "have", "had", "will", "would", "can", "could", "should", "s",
        "say", "says", "said", "how", "when", "where", "who",
    ]
    /// Things made of text, whose lines hold words.
    private static let textNouns: Set<String> = [
        "note", "notes", "mail", "mails", "email", "emails", "message", "messages", "reminder", "reminders", "file", "files",
        "line", "lines", "item", "items", "entry", "entries", "point", "points", "row", "rows", "paragraph", "paragraphs",
        "sentence", "sentences", "todo", "todos", "task", "tasks", "list", "lists", "document", "documents", "doc", "docs",
        "page", "pages", "record", "records", "bullet", "bullets", "one", "ones", "them", "these", "those", "everything",
        "anything", "chat", "chats", "thread", "threads",
    ]
    /// Asked for as values, not as lines.
    private static let valueNouns: Set<String> = [
        "totals", "amounts", "sums", "costs", "prices", "rents", "fees", "charges", "balances", "salaries", "dates", "times",
        "deadlines", "numbers", "values", "rates", "averages", "names", "addresses", "details", "reasons",
    ]
}
