import Foundation

/// Turns the citation markers in answer text into source numbers, into
/// nothing, or into the source's name, whichever `CitationPlace` finds safe
/// for the sentence. A run of sentences citing the same sources is numbered
/// once, at its end. The text comes from `CitationMarkerForms`: plain
/// markers, each behind what it cites.
struct AnswerCitationResolver {
    private static let marker = CitationMarkerForms.marker
    /// Markers on one line with nothing but separators between them, and the
    /// blanks before them.
    private static let group = try! NSRegularExpression(
        pattern: #"\s*"# + marker + #"(?:(?:[^\S\n]|[,;&]|\b(?:and|or)\b)*"# + marker + ")*", options: .caseInsensitive
    )
    /// Markers directly behind one another.
    private static let run = try! NSRegularExpression(pattern: marker + #"(?:[^\S\n]*"# + marker + ")*")
    /// How much text before a marker is looked at.
    private static let reach = 60

    private let sourcesByCitation: [String: AnswerSource]
    private let showsNumbers: Bool
    private var groups: [[Int]] = []
    private var nextGroup = 0

    init(sources: [AnswerSource], showsNumbers: Bool) {
        sourcesByCitation = Dictionary(
            sources.flatMap { source in source.citationIDs.map { ($0, source) } },
            uniquingKeysWith: { first, _ in first }
        )
        self.showsNumbers = showsNumbers
    }

    /// Notes the citations of `text`. Every text of an answer is scanned, in
    /// order, before the first is resolved.
    mutating func scan(_ text: String) {
        groups += matches(in: text).map { sources(in: String(text[$0])).map(\.id) }
    }

    /// `text` without its markers, numbered where a number helps. Texts are
    /// resolved in the order they were scanned.
    mutating func resolve(_ text: String) -> String {
        var result = ""
        var position = text.startIndex
        var lastPlace: CitationPlace?
        for range in matches(in: text) {
            let numbers = nextGroup < groups.count ? groups[nextGroup] : []
            let repeats = nextGroup + 1 < groups.count && groups[nextGroup + 1] == numbers
            nextGroup += 1

            let between = text[position..<range.lowerBound]
            result += between
            position = range.upperBound
            let blanks = text[range].prefix(while: \.isWhitespace)
            let markers = String(text[range].dropFirst(blanks.count))
            let rest = String(text[position...].prefix(Self.reach).prefix { !$0.isNewline })

            // A marker on the line below one that is named is named as well.
            let continues = lastPlace == .unclear && between.allSatisfy(\.isWhitespace)
            let place = continues ? .unclear : CitationPlace.of(after: Self.end(of: result) + blanks, before: rest)
            lastPlace = place
            switch place {
            case .reference:
                if CitationPlace.startsNewText(rest) {
                    if blanks.contains(where: \.isNewline) { result += blanks }
                } else {
                    if result.last == "," { result.removeLast() }
                    // "Acme Inc. [S1]." has one full stop too many.
                    if rest.hasPrefix("."), result.last.map({ ".!?".contains($0) }) ?? true {
                        position = text.index(after: position)
                    }
                }
                if showsNumbers, !numbers.isEmpty, !repeats { result += Self.numbered(numbers) }
            case .object, .unclear:
                if blanks.isEmpty, let last = result.last, last.isLetter || last.isNumber || ".!?,;:%)]}”".contains(last) {
                    result += " "
                }
                result += blanks + named(markers, inBrackets: place == .unclear, isWhole: CitationPlace.isClosing(rest))
                if let next = rest.first, next.isLetter || next.isNumber { result += " " }
            }
        }
        return result + text[position...]
    }

    /// The last characters of `text`, with a line break where it starts.
    private static func end(of text: String) -> String {
        let end = text.suffix(reach)
        return end.startIndex == text.startIndex ? "\n" + end : String(end)
    }

    // MARK: Names

    /// `markers` with the names of their sources in their place. What is
    /// written between them stays, because it can belong to the sentence:
    /// "According to [S1], [S2] is wrong."
    ///
    /// - Parameter isWhole: The statement ends with them, so markers of one
    ///   app are one thing and it is named once.
    private func named(_ markers: String, inBrackets: Bool, isWhole: Bool) -> String {
        if isWhole, Set(sources(in: markers).map(\.sourceName)).count == 1 { return name(of: markers, inBrackets: inBrackets) }
        var result = ""
        var position = markers.startIndex
        for match in Self.run.matches(in: markers, range: NSRange(markers.startIndex..., in: markers)) {
            guard let range = Range(match.range, in: markers) else { continue }
            result += markers[position..<range.lowerBound] + name(of: String(markers[range]), inBrackets: inBrackets)
            position = range.upperBound
        }
        return result + markers[position...]
    }

    /// The names of the sources `markers` cite, each once. While text still
    /// arrives its sources are not known yet.
    private func name(of markers: String, inBrackets: Bool) -> String {
        let sources = sources(in: markers)
        let names = sources.map(\.sourceName).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        guard let last = names.last else { return inBrackets ? "(source)" : "the source" }
        guard inBrackets else {
            return names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        }
        return "(" + names.map { name in
            showsNumbers ? name + Self.numbered(sources.filter { $0.sourceName == name }.map(\.id)) : name
        }.joined(separator: ", ") + ")"
    }

    private static func numbered(_ numbers: [Int]) -> String {
        AnswerSourceReference.space + AnswerSourceReference.markdown(for: numbers)
    }

    /// The sources `markers` cite, each once, in the order of their numbers.
    private func sources(in markers: String) -> [AnswerSource] {
        CitationValidator.citationIDs(in: markers).compactMap { sourcesByCitation[$0] }
            .reduce(into: [Int: AnswerSource]()) { $0[$1.id] = $1 }.values.sorted { $0.id < $1.id }
    }

    /// Groups of markers in `text`. A bracketed letter and number no source
    /// has is only a marker when it looks like the ones asked for (`S1`),
    /// and none is in code.
    private func matches(in text: String) -> [Range<String.Index>] {
        let code = CitationMarkerForms.codeSpans(in: text)
        return Self.group.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text), !code.contains(where: { $0.overlaps(range) }) else { return nil }
            let isCitation = CitationValidator.citationIDs(in: String(text[range])).contains {
                sourcesByCitation[$0] != nil || $0.hasPrefix("S")
            }
            return isCitation ? range : nil
        }
    }
}
