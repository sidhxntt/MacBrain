import Foundation

/// The list of sources a model writes under its answer although the app
/// lists them itself: "Sources: [S1]", or a heading over a list of them.
struct WrittenSourceList {
    /// The sources the answer may cite.
    let cards: [ChatCitationCard]

    init(cards: [ChatCitationCard]) { self.cards = cards }

    init(evidence: [RetrievalEvidence]) {
        cards = ChatCitationCard.parse(from: CitationValidator.renderedSources(for: evidence))
    }

    private static let heading = try! NSRegularExpression(
        pattern: #"^\s*(?:[-*+•]\s+)?(?:#{1,6}\s*)?(?:\*\*|__)?(?:Sources?|References?|Citations?)\b(?:\*\*|__)?\s*:?\s*(?:\*\*|__)?\s*(.*)$"#,
        options: .caseInsensitive
    )
    private static let itemPrefix = #"^\s*(?:[-*+•]|\d{1,3}[.)])\s+"#
    /// Words that may stand between the names of sources.
    private static let joiningWords: Set<String> = [
        "and", "from", "in", "the", "my", "your", "note", "notes", "email", "emails", "message", "messages", "event",
        "part", "page", "source", "sources",
    ]

    /// `text` without such lists. A list under that heading that is not of
    /// the answer's sources is content and stays, and so does one that is
    /// all there is.
    func removed(from text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        while let range = lastList(in: lines) {
            var kept = lines
            kept.removeSubrange(range)
            guard kept.contains(where: { !isBlank($0) }) else { break }
            lines = kept
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func lastList(in lines: [String]) -> Range<Int>? {
        var isCode = false
        var last: Range<Int>?
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { isCode.toggle() }
            guard !isCode, let rest = Self.textAfterHeading(line) else { continue }
            if let end = listEnd(after: index, rest: rest, in: lines) { last = index..<end }
        }
        return last
    }

    /// Where the list whose heading is at `heading` ends, or `nil` when it
    /// is not a list of the answer's sources.
    private func listEnd(after heading: Int, rest: String, in lines: [String]) -> Int? {
        guard rest.isEmpty || isReference(rest) else { return nil }
        var end = heading + 1
        var index = end
        while index < lines.count {
            let line = lines[index]
            if !isBlank(line) {
                let isItem = line.range(of: Self.itemPrefix, options: .regularExpression) != nil
                let text = line.replacingOccurrences(of: Self.itemPrefix, with: "", options: .regularExpression)
                guard isEntry(text, isItem: isItem) else {
                    // An item that is something else: the list is content.
                    if isItem, rest.isEmpty { return nil }
                    break
                }
                end = index + 1
            }
            index += 1
        }
        if rest.isEmpty, end == heading + 1 {
            // A heading left over nothing.
            return index == lines.count && !cards.isEmpty ? end : nil
        }
        return end
    }

    /// Whether a line under the heading is one of the sources: it opens with
    /// a marker, holds nothing but a source's name, or cites a source and
    /// repeats a word of its title.
    private func isEntry(_ text: String, isItem: Bool) -> Bool {
        let text = canonical(text)
        if text.range(of: "^" + CitationMarkerForms.run, options: .regularExpression) != nil || isReference(text) { return true }
        guard isItem else { return false }
        let cited = CitationValidator.citationIDs(in: text)
        let words = Set(Self.words(CitationValidator.removingCitationMarkers(from: text)).filter { $0.count > 3 })
        return cards.contains { card in
            cited.contains(card.citationID) && names(of: card).contains { !words.isDisjoint(with: Self.words($0)) }
        }
    }

    /// Whether `text` holds nothing but markers and names of sources.
    private func isReference(_ text: String) -> Bool {
        let text = canonical(text)
        var rest = CitationValidator.removingCitationMarkers(from: text)
        for name in cards.flatMap(names).sorted(by: { $0.count > $1.count }) where !name.isEmpty {
            rest = rest.replacingOccurrences(of: name, with: " ", options: .caseInsensitive)
        }
        let isNamed = rest != text
        return isNamed && Self.words(rest).allSatisfy { Self.joiningWords.contains($0) || $0.allSatisfy(\.isNumber) }
    }

    private func names(of card: ChatCitationCard) -> [String] {
        let kind = SourceConnectorKind(rawValue: card.sourceType)
        return [card.title, AnswerRecordTitle.withoutPart(card.title), card.sourceType, kind?.friendlyName, kind?.displayName]
            .compactMap { $0 }
    }

    private func canonical(_ text: String) -> String {
        CitationMarkerForms.canonical(text, known: Set(cards.map(\.citationID)))
    }

    private static func textAfterHeading(_ line: String) -> String? {
        guard let match = heading.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let rest = Range(match.range(at: 1), in: line) else { return nil }
        return line[rest].trimmingCharacters(in: .whitespaces)
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private func isBlank(_ line: String) -> Bool { line.allSatisfy(\.isWhitespace) }
}
