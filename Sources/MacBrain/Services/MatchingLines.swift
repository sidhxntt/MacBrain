import Foundation

/// "Which of my chores are repairs?": a question that asks for the lines of
/// a list that carry a name. The small local model lists every line of the
/// record it is shown, so the choice is made here: it is shown only those.
///
/// Read literally, and only for one plural noun that closes the question.
/// "Which chores are about the garden?" asks what the lines mean, so
/// the whole list is left to the model.
enum MatchingLines {
    /// The words a matching line must hold, folded as
    /// `EvidencePresentation.matchKey`; `nil` for any other question.
    static func words(askedIn question: String) -> Set<String>? {
        // "Do this first. Then: which of my chores are repairs?"
        guard let sentence = question.split(whereSeparator: { ".!?:\n".contains($0) })
            .last(where: { $0.contains(where: \.isLetter) }) else { return nil }
        let tokens = SourceVocabulary.normalize(String(sentence)).tokens
        guard let which = tokens.firstIndex(where: { ["which", "what"].contains($0) }) else { return nil }
        let asked = Array(tokens[which...])
        // "which of my chores are repairs": one plural noun, at the end.
        if asked.starts(with: ["which", "of", "my"]), asked.count >= 6, asked[asked.count - 2] == "are",
           let last = asked.last, last.count >= 5, last.hasSuffix("s"), !last.hasSuffix("ss") {
            return [EvidencePresentation.matchKey(last)]
        }
        return nil
    }

    /// `text` with only its lines that hold all of `words`; `nil` when it is
    /// no list (fewer than three lines), none of its lines does, or it does
    /// not show what belongs to one of them.
    ///
    /// A matching line with lines under it is a heading ("Repairs" above
    /// "- Boiler valve"): the items asked for are those lines, which hold
    /// the word only by standing there. Bullets, numbers, indents, colons and
    /// bold show which lines those are. A plain line among plain lines may be
    /// an item ("Bike repair") or a heading ("Repairs this week"), and no
    /// wording tells the two apart: the list is then left whole.
    static func keeping(_ words: Set<String>, in text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map(Line.init)
            .filter { $0.text.contains(where: { $0.isLetter || $0.isNumber }) }
        guard lines.count >= 3 else { return nil }
        var kept = Set<Int>()
        for index in lines.indices where words.isSubset(of: lines[index].words) {
            let under = lines[index].covers(lines[(index + 1)...])
            if under.isEmpty, lines[index].marker == nil, index + 1 < lines.count, !lines[index + 1].isHeading { return nil }
            kept.insert(index)
            kept.formUnion(under.indices)
        }
        return kept.isEmpty ? nil : kept.sorted().map { String(lines[$0].text) }.joined(separator: "\n")
    }

    /// One line of a list, by how it is written.
    private struct Line {
        let text: Substring
        let words: Set<String>
        /// What an item starts with: a bullet, a check box ("☐" for any), a
        /// number ("1" for any). `nil` for plain text.
        let marker: Character?
        /// Ends with a colon, starts with "#" or is all bold.
        let isHeading: Bool
        let indent: Int

        init(_ line: Substring) {
            text = line
            words = HybridEvidenceRetriever.wordKeys(of: String(line))
            indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            let body = line.trimmingCharacters(in: .whitespaces)
            let isBold = body.wholeMatch(of: /(\*\*|__)[^*_]+(\*\*|__):?/) != nil
            isHeading = body.hasPrefix("#") || body.hasSuffix(":") || isBold
            if isBold {
                marker = nil
            } else if body.prefixMatch(of: /([-*•◦▪‣–—+]\s*)?([☐☑✓✔]|\[[ xX]?\])/) != nil {
                marker = "☐"
            } else if body.prefixMatch(of: /\d{1,3}[.)]\s/) != nil {
                marker = "1"
            } else {
                marker = body.first.flatMap { "-*•◦▪‣–—+".contains($0) ? $0 : nil }
            }
        }

        /// The lines of `rest` that stand under this one: those indented
        /// deeper, and at the same indent, under plain text, the items that
        /// follow it; under an item, what is not marked as it is ("1.
        /// Errands" above "- Go to the bank" or plain lines); under a
        /// heading written as one, all up to the next such heading.
        func covers(_ rest: ArraySlice<Line>) -> ArraySlice<Line> {
            let under = rest.prefix { line in
                line.indent > indent || line.indent == indent && line.marker != marker && (marker != nil || line.marker != nil)
            }
            guard under.isEmpty, isHeading else { return under }
            return rest.prefix { !$0.isHeading && $0.indent >= indent }
        }
    }
}
