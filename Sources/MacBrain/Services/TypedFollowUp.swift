import Foundation

/// Reads a follow-up that only changes the date or the kind of item of a
/// typed question ("How many texts came on 2 May?", then "And on
/// 3 May?" or "And notes?") as that question with the new date or
/// noun in place of the old one.
///
/// Such a follow-up has no operation of its own, so on its own it would be
/// searched as text. Only a prompt with nothing else in it is rewritten:
/// one more content word makes it a question in its own right. The caller
/// uses the rewritten question only when it plans to a typed operation.
struct TypedFollowUp: Sendable {
    let dates: DatePhraseResolver

    /// How many follow-ups are walked back to the question they continue.
    static let maximumChainLength = 6

    /// The question `prompt` stands for, or `nil` when it is not such a
    /// follow-up.
    func question(for prompt: String, conversation: [ChatMessage]) -> String? {
        let asked = conversation.filter { $0.role == .user }.map(\.text)
        return question(for: prompt, asked: asked.suffix(Self.maximumChainLength))
    }

    /// The question before with its date replaced by the one `prompt` gives;
    /// `nil` when `prompt` changes something else, or when that question had
    /// no date to replace. Only follow-ups about the same question may stand
    /// in between: behind any other question lies another topic.
    func redatedQuestion(for prompt: String, conversation: [ChatMessage]) -> String? {
        // Thanks and greetings are no topic.
        var asked = conversation.filter { $0.role == .user && SmallTalkReply.reply(to: $0.text) == nil }
            .map(\.text).suffix(Self.maximumChainLength)
        switch change(in: prompt) {
        case .date, .dayOfMonth: break
        case .noun, nil: return nil
        }
        // "For how many people?" in between is still about the dated question.
        while let last = asked.last, asked.count > 1, dates.bestMatch(in: last, preferring: .past) == nil, change(in: last) == nil,
              Self.opensWithPreposition(last) || FollowUpResolver().continuesConversation(last, after: asked.dropLast().last) {
            asked.removeLast()
        }
        // The question before may itself be such a follow-up ("and on the
        // 5th?"), with the date it stands for.
        guard let last = asked.last,
              dates.bestMatch(in: question(for: last, asked: asked.dropLast()) ?? last, preferring: .past) != nil
        else { return nil }
        return question(for: prompt, asked: asked)
    }

    /// "For how many people?", "At what time?": half a sentence that takes
    /// its verb from the question before it.
    private static func opensWithPreposition(_ question: String) -> Bool {
        let tokens = SourceVocabulary.normalize(question).tokens
        return tokens.count <= 5 && ["for", "at", "with", "from", "to", "on", "in", "by", "until"].contains(tokens.first)
            && ["what", "which", "how", "who", "whom"].contains(tokens.dropFirst().first)
    }

    private func question(for prompt: String, asked: ArraySlice<String>) -> String? {
        guard let change = change(in: prompt), let last = asked.last else { return nil }
        let earlier = asked.dropLast()
        // The question before may itself be such a follow-up.
        let previous = question(for: last, asked: earlier) ?? last
        switch change {
        case .date(let phrase): return replacingDate(in: previous, with: phrase)
        case .dayOfMonth(let day): return replacingDay(in: previous, with: day)
        case .noun(let noun, let kind): return replacingNoun(in: previous, with: noun, of: kind)
        }
    }

    // MARK: What the follow-up changes

    private enum Change {
        case date(String)
        /// "the 9th", of the month the question before named.
        case dayOfMonth(Int)
        case noun(String, SourceConnectorKind)
    }

    private func change(in prompt: String) -> Change? {
        if let match = dates.bestMatch(in: prompt, preferring: .past) {
            let phrase = match.boundRange.map { String(prompt[$0.lowerBound..<match.phraseRange.upperBound]) }
                ?? match.phrase
            let start = match.boundRange?.lowerBound ?? match.phraseRange.lowerBound
            let rest = String(prompt[..<start]) + " " + String(prompt[match.phraseRange.upperBound...])
            return Self.isFiller(SourceVocabulary.normalize(rest).tokens) ? .date(phrase) : nil
        }
        let tokens = SourceVocabulary.normalize(prompt).tokens
        let content = tokens.filter { !Self.fillers.contains($0) }
        guard (1...3).contains(content.count) else { return nil }
        if content.count == 1, let day = Self.ordinalDay(content[0]) { return .dayOfMonth(day) }
        let noun = content.joined(separator: " ")
        // Only the bare noun after an opener continues a count: "contacts"
        // on its own names a source, it does not ask how many.
        guard tokens.first.map(Self.openers.contains) == true,
              let kind = SourceVocabulary.countNounKind(of: noun) else { return nil }
        return .noun(noun, kind)
    }

    private static func isFiller(_ tokens: [String]) -> Bool {
        tokens.count <= 5 && tokens.allSatisfy(fillers.contains)
    }

    private static func ordinalDay(_ token: String) -> Int? {
        guard let match = token.wholeMatch(of: /(\d{1,2})(?:st|nd|rd|th)/), let day = Int(match.1),
              (1...31).contains(day) else { return nil }
        return day
    }

    private static let openers: Set<String> = ["and", "what", "how", "then", "also", "ok", "okay"]
    private static let fillers: Set<String> = openers.union([
        "about", "so", "for", "on", "in", "during", "now", "the", "same", "my", "of", "just",
    ])

    // MARK: The question it stands for

    private func replacingDate(in question: String, with phrase: String) -> String {
        guard let match = dates.bestMatch(in: question, preferring: .past) else {
            return Self.trimmingEnd(of: question) + " " + phrase
        }
        let start = match.boundRange?.lowerBound ?? match.phraseRange.lowerBound
        return question.replacingCharacters(in: start..<match.phraseRange.upperBound, with: phrase)
    }

    private func replacingDay(in question: String, with day: Int) -> String? {
        guard let match = dates.bestMatch(in: question, preferring: .past),
              match.range.granularity == .day,
              let named = dates.resolve(match.range.firstDay)
        else { return nil }
        let start = match.boundRange?.lowerBound ?? match.phraseRange.lowerBound
        // Written out: the gate reads a question word by word, without "-".
        let month = named.start.formatted(
            Date.FormatStyle(locale: Locale(identifier: "en_US_POSIX"), calendar: Calendar(identifier: .gregorian), timeZone: dates.timeZone)
                .month(.wide).year()
        )
        // "the 31st" of a month without one names no day.
        guard dates.resolve("\(day) \(month)") != nil else { return nil }
        return question.replacingCharacters(in: start..<match.phraseRange.upperBound, with: "on \(day) \(month)")
    }

    private func replacingNoun(in question: String, with noun: String, of kind: SourceConnectorKind) -> String? {
        let normalized = SourceVocabulary.normalize(question)
        guard normalized.containsAnyPhrase(["how many", "number of", "count", "total number"]),
              let old = SourceVocabulary.countNoun(in: normalized), old.kind != kind,
              let range = question.range(
                  of: #"\b"# + old.noun.replacingOccurrences(of: " ", with: #"\s+"#) + #"\b"#,
                  options: [.regularExpression, .caseInsensitive]
              )
        else { return nil }
        return question.replacingCharacters(in: range, with: noun)
    }

    private static func trimmingEnd(of question: String) -> String {
        var question = question
        while let last = question.last, !(last.isLetter || last.isNumber) { question.removeLast() }
        return question
    }
}
