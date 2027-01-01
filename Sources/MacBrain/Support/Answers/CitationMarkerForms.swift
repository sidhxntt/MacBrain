import Foundation

/// The ways a model writes citation markers, brought to the one form the
/// rest of the app reads: `[S1][S2]`. Models also write `[S1, S2]`,
/// `[S1-S3]`, `([S1])`, `(S1)` and `**[S1]**`; read as plain text, those
/// would neither be checked nor hidden.
enum CitationMarkerForms {
    private static let id = #"[A-Za-z]\d+"#
    private static let ids = id + #"(?:\s*(?:[,;/&+–—-]|and|to)?\s*"# + id + ")*"
    private static let label = #"(?:(?:sources?|see also|see|refs?|references?|citations?|from|per)\s*:?\s*)?"#
    static let marker = "(?:" + CitationSupportCheck.markerPattern + ")"
    /// Markers with nothing but separators between them.
    static let run = marker + #"(?:[\s,;]*"# + marker + ")*"
    private static let listed = marker + #"(?:(?:[\s,;&]|and)*"# + marker + ")*"

    private static let bracketed = expression(#"[\[【]\s*"# + label + "(" + ids + #")\s*[\]】]"#)
    private static let parenthesised = expression(#"(?<![\]\w])\(\s*"# + label + "(" + ids + #")\s*\)"#)
    private static let span = expression("(" + marker + ")[–—-](" + marker + ")")
    private static let wrapped = expression(#"\(\s*"# + label + "(" + listed + #")\s*\)"#)
    private static let separator = expression(#"(?<=[\])])(?:[\s,;&]|and)+(?=\[)"#)
    private static let singleID = expression(id)
    private static let emphasised = expression(#"(?<!\w)(\*{1,3}|_{1,3})("# + run + #")\1"#)
    private static let codeSpan = expression(#"`[^`\n]+`"#)
    private static let onlyMarkers = expression("^" + run + "$")

    /// `text` with every marker in the plain form. Code keeps its brackets,
    /// and so does anything that names no citation.
    ///
    /// - Parameter known: The IDs of the sources the text may cite.
    static func canonical(_ text: String, known: Set<String>) -> String {
        var isCode = false
        return text.components(separatedBy: "\n").map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                isCode.toggle()
                return line
            }
            guard !isCode, line.contains(where: { "[(【".contains($0) }) else { return line }
            return canonicalLine(line, known: known)
        }.joined(separator: "\n")
    }

    /// The parts of `text` inside single backticks.
    static func codeSpans(in text: String) -> [Range<String.Index>] {
        codeSpan.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }

    private static func canonicalLine(_ line: String, known: Set<String>) -> String {
        // A marker alone in backticks is a citation; other code is code.
        let line = replacing(codeSpan, in: line) { groups in
            let inner = canonicalText(String(groups[0].dropFirst().dropLast()), known: known)
            return matches(onlyMarkers, inner) ? inner : nil
        }
        var result = ""
        var position = line.startIndex
        for code in codeSpans(in: line) {
            result += canonicalText(String(line[position..<code.lowerBound]), known: known) + line[code]
            position = code.upperBound
        }
        return result + canonicalText(String(line[position...]), known: known)
    }

    private static func canonicalText(_ text: String, known: Set<String>) -> String {
        var text = replacing(bracketed, in: text) { groups in
            let ids = expanded(groups[1], known: known)
            guard ids.contains(where: { known.contains($0) || $0.hasPrefix("S") }) else { return nil }
            return markers(ids)
        }
        // Round brackets are ordinary punctuation, so one of the IDs must
        // be a source.
        text = replacing(parenthesised, in: text) { groups in
            let ids = expanded(groups[1], known: known)
            guard ids.contains(where: known.contains),
                  ids.allSatisfy({ known.contains($0) || $0.hasPrefix("S") }) else { return nil }
            return markers(ids)
        }
        text = replacing(span, in: text) { groups in
            let ends = groups[1...].flatMap { CitationValidator.citationIDs(in: $0) }
            return markers(expanded(ends.joined(separator: "-"), known: known))
        }
        text = replacing(wrapped, in: text) { groups in
            replacing(separator, in: groups[1]) { _ in "" }
        }
        return replacing(emphasised, in: text) { $0[2] }
    }

    /// The IDs a list names, ranges written out: "S1-S3" is S1, S2 and S3.
    /// One written in lower case is the source's own.
    private static func expanded(_ list: String, known: Set<String>) -> [String] {
        let whole = NSRange(list.startIndex..., in: list)
        var result: [String] = []
        var end = list.startIndex
        for match in singleID.matches(in: list, range: whole) {
            guard let range = Range(match.range, in: list) else { continue }
            let written = String(list[range])
            let next = known.contains(written.uppercased()) ? written.uppercased() : written
            let joint = list[end..<range.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
            if let last = result.last, ["-", "–", "—", "to"].contains(joint), last.prefix(1) == next.prefix(1),
               let from = Int(last.dropFirst()), let to = Int(next.dropFirst()), from < to, to - from <= 20 {
                result += ((from + 1)..<to).map { "\(next.prefix(1))\($0)" }
            }
            result.append(next)
            end = range.upperBound
        }
        return result
    }

    private static func markers(_ ids: [String]) -> String { ids.map { "[\($0)]" }.joined() }

    // MARK: Markers before their text

    private static let prefix = #"\s*(?:(?:[-*+•>]|\d{1,3}[.)]|#{1,6})\s+)*"#
    private static let leading = expression("^(" + prefix + #")(\*{1,3}|_{1,2})?("# + listed + ")(.*)$")
    private static let groups = expression(listed)
    /// `text` with each marker written before what it cites moved behind it,
    /// where every other marker is ("[S1] Paint it." is "Paint it. [S1]"),
    /// if that text is whole without it.
    /// Lines keep their breaks. A line of markers only belongs to the text
    /// above it, or, when the text opens with one, to the text below.
    static func markersAfterText(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let first = lines.first(where: { !isBlank($0) }), isMarkersOnly(first),
           firstMatch(leading, first)?[1].allSatisfy(\.isWhitespace) == true {
            lines = joiningMarkersToNextLine(lines)
        }
        return lines.map { line in
            guard let groups = firstMatch(leading, line) else { return line }
            let (prefix, emphasis, written, rest) = (groups[1], groups[2], groups[3], groups[4])
            let markers = joined(written)
            if isMarkersOnly(line) { return prefix.isEmpty ? markers + rest : markers }
            // Anything else may need the marker as its first word.
            guard CitationPlace.startsNewText(rest, afterLabel: true) else { return line }
            let body = rest.replacingOccurrences(of: #"^\s*(?:[:–—-]\s+)?"#, with: "", options: .regularExpression)
            return prefix + emphasis + moving(markers, into: body)
        }.joined(separator: "\n")
    }

    /// "[S1] and [S2]" as one run, for a place behind the text.
    private static func joined(_ markers: String) -> String { replacing(separator, in: markers) { _ in "" } }

    /// `body`, which followed `markers`, with them, and any other markers
    /// that open a sentence in the same way, after what they cite.
    private static func moving(_ markers: String, into body: String) -> String {
        let found = groups.matches(in: body, range: NSRange(body.startIndex..., in: body))
            .compactMap { Range($0.range, in: body) }
        func isLeading(_ range: Range<String.Index>) -> Bool {
            guard let before = body[..<range.lowerBound].last(where: { !$0.isWhitespace }) else { return true }
            return ".!?:;".contains(before)
                && CitationPlace.startsNewText(String(body[range.upperBound...].prefix(20)))
        }
        // A line that closes with a marker has the others behind their text.
        let closes = found.last.map { !body[$0.upperBound...].contains { $0.isLetter || $0.isNumber } } ?? false
        var result = ""
        var pending = markers
        var position = body.startIndex
        for range in (closes ? [] : found.filter(isLeading)) {
            result += placing(pending, in: String(body[position..<range.lowerBound])) + " "
            pending = joined(String(body[range]))
            position = body[range.upperBound...].firstIndex { !$0.isWhitespace } ?? body.endIndex
        }
        return result + placing(pending, in: String(body[position...]))
    }

    /// `text` with `markers` after it; when `text` goes on to cite something
    /// else, after its first sentence.
    private static func placing(_ markers: String, in text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let other = text.range(of: run, options: .regularExpression) else { return "\(text) \(markers)" }
        if let end = text[..<other.lowerBound].range(of: #"[.!?](?=\s+\S)"#, options: .regularExpression) {
            return "\(text[..<end.upperBound]) \(markers)\(text[end.upperBound...])"
        }
        guard !text[other.upperBound...].contains(where: { $0.isLetter || $0.isNumber }) else { return "\(text) \(markers)" }
        return "\(text[..<other.lowerBound])\(markers)\(text[other.lowerBound...])"
    }

    private static func joiningMarkersToNextLine(_ lines: [String]) -> [String] {
        var result: [String] = []
        var waiting: String?
        for line in lines {
            if isMarkersOnly(line), !isBlank(line) {
                waiting = [waiting, line.trimmingCharacters(in: .whitespaces)].compactMap { $0 }.joined()
            } else if let markers = waiting, !isBlank(line) {
                let start = line.range(of: "^" + prefix, options: .regularExpression)?.upperBound ?? line.startIndex
                result.append("\(line[..<start])\(markers) \(line[start...])")
                waiting = nil
            } else if waiting == nil {
                result.append(line)
            }
        }
        return result + (waiting.map { [$0] } ?? [])
    }

    private static func isMarkersOnly(_ line: String) -> Bool {
        guard let groups = firstMatch(leading, line) else { return false }
        return !groups[4].contains { $0.isLetter || $0.isNumber }
    }

    private static func isBlank(_ line: String) -> Bool { line.allSatisfy(\.isWhitespace) }

    // MARK: Expressions

    private static func expression(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func firstMatch(_ expression: NSRegularExpression, _ text: String) -> [String]? {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).map { groups(of: $0, in: text) }
    }

    private static func groups(of match: NSTextCheckingResult, in text: String) -> [String] {
        (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }

    /// `text` with each match replaced; `nil` keeps the match as it is.
    private static func replacing(
        _ expression: NSRegularExpression, in text: String, with replacement: ([String]) -> String?
    ) -> String {
        var result = ""
        var position = text.startIndex
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text),
                  let replaced = replacement(groups(of: match, in: text)) else { continue }
            result += text[position..<range.lowerBound] + replaced
            position = range.upperBound
        }
        return result + text[position...]
    }
}
