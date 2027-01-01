import Foundation

/// Reads one line of a typed answer's list, as `StructuredAnswerRenderer`
/// writes it: `- title · detail · detail [S1]`.
enum AnswerRecordParser {
    static let separator = " · "

    /// `nil` unless the line starts with the title of the source it cites,
    /// which tells a record's row from a bullet a model wrote.
    static func record(in line: String, cards: [String: ChatCitationCard]) -> AnswerRecord? {
        guard line.hasPrefix("- "), line.hasSuffix("]"),
              let open = line.range(of: " [", options: .backwards),
              let card = cards[String(line[open.upperBound...].dropLast())],
              // "- [S1]": a marker without a row.
              let start = line.index(line.startIndex, offsetBy: 2, limitedBy: open.lowerBound)
        else { return nil }
        let content = line[start..<open.lowerBound]
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard content == card.title || content.hasPrefix(card.title + separator) else { return nil }

        let details = content.dropFirst(card.title.count).components(separatedBy: separator)
            .map(plain).filter { !$0.isEmpty }
        let time = details.firstIndex(where: isTime)
        let others = details.enumerated().filter { $0.offset != time }.map(\.element)
        return AnswerRecord(
            citationID: card.citationID,
            title: card.title,
            detail: others.isEmpty ? nil : others.joined(separator: separator),
            time: time.map { details[$0] },
            sourceType: card.sourceType,
            url: card.url
        )
    }

    /// A detail without its lead-in and without an address that follows a
    /// name ("from Riya Shah <riya@example.com>" in older answers).
    private static func plain(_ detail: String) -> String {
        var detail = detail.trimmingCharacters(in: .whitespaces)
        if detail.hasPrefix("from ") { detail.removeFirst(5) }
        return detail.replacingOccurrences(of: #"\s+<[^<>\s]+@[^<>\s]+>$"#, with: "", options: .regularExpression)
    }

    private static func isTime(_ detail: String) -> Bool {
        detail.range(
            of: #"\b\d{1,2}:\d{2}\b|\ball day$|^(?:was )?due |^no due date$|^completed\b|^(?:modified|taken) |^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) \d{1,2} "#,
            options: .regularExpression
        ) != nil
    }
}
